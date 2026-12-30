import Foundation

/// Only for disposable, newly serialized Quartz output before validation and atomic replacement.
/// The caller must discard the scratch directory on any error, including an interrupted write.
nonisolated enum PDFKitSaveRepair {
    private typealias PDF = PDFContentStreamEditor
    private struct Patch {
        let range: Range<Int>
        let replacement: Data
    }

    // Quartz emits a name with singly or doubly escaped spaces in place of the DA string.
    // Decode just a font/size and optional grayscale, RGB or CMYK operation, in either order.
    static func appearanceString(_ raw: String) -> String? {
        guard raw.first == "/", raw.utf8.count < 2048 else { return nil }
        let separator = raw.contains("#2320") ? "#2320" : "#20"
        var parts = raw.dropFirst().components(separatedBy: separator).filter { !$0.isEmpty }
        func number(_ token: String) -> Double? {
            guard token.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 || $0 == 43 || $0 == 45 }),
                  let value = Double(token), value.isFinite else { return nil }
            return value
        }
        guard let tf = parts.firstIndex(of: "Tf"), tf >= 2,
              let size = number(parts[tf-1]), size >= 0 else { return nil }
        if parts.count != 3 {
            guard tf == 2 || tf == parts.count - 1 else { return nil }
            let color = tf == 2 ? parts[3...] : parts[..<(tf-2)]
            guard let op = color.last, let count = ["g": 1, "rg": 3, "k": 4][op],
                  color.count == count + 1, color.dropLast().allSatisfy({ number($0) != nil }) else { return nil }
        }
        var font = parts[tf-2].replacingOccurrences(of: "#23", with: "#")
        if font.lowercased().hasPrefix("#2f") { font.removeFirst(3) }
        // '+' is legal in a subset name. Keep all other #XX escapes inside the name
        // so a decoded delimiter cannot become another operand in the program.
        font = font.replacingOccurrences(of: "#2B", with: "+", options: .caseInsensitive)
        let bytes = Array(font.utf8)
        guard !bytes.isEmpty else { return nil }
        for (i, byte) in bytes.enumerated() {
            guard byte > 32, byte < 127, !PDF.isPDFDictDelimiter(byte) else { return nil }
            if byte == 35 {
                guard i + 2 < bytes.count, let value = UInt8(String(decoding: bytes[i+1...i+2], as: UTF8.self), radix: 16),
                      value != 0 else { return nil }
            }
        }
        parts[tf-2] = "/" + font.replacingOccurrences(of: "\\", with: "\\\\")
        return "(" + parts.joined(separator: " ") + ")"
    }

    struct Metrics {
        fileprivate(set) var bytesRead = 0
        fileprivate(set) var bytesWritten = 0
        fileprivate(set) var peakScratchBytes = 0
        fileprivate(set) var patches = 0
    }

    @discardableResult
    static func normalize(_ scratch: URL) throws -> Metrics {
        let handle = try FileHandle(forUpdating: scratch)
        do {
            let size = try handle.seekToEnd()
            guard let count = Int(exactly: size) else { throw PDFDocumentSaver.SaveError.writtenFileIsUnreadable(scratch.lastPathComponent) }
            let work = Scratch(handle: handle, size: count, name: scratch.lastPathComponent)
            try work.repair()
            try handle.close()
            return work.metrics
        } catch {
            try? handle.close()
            throw error
        }
    }

    private final class Scratch {
        let handle: FileHandle
        let size: Int
        let invalid: PDFDocumentSaver.SaveError
        var metrics = Metrics()
        var objects: [(id: Int, offset: Int, limit: Int)] = []
        var patches: [Patch] = []
        var table = Data()
        var buffered: Data?
        var start = 0
        var rows = 0

        init(handle: FileHandle, size: Int, name: String) {
            self.handle = handle
            self.size = size
            self.invalid = .writtenFileIsUnreadable(name)
            metrics.peakScratchBytes = size
        }

        func read(_ offset: Int, _ count: Int) throws -> Data {
            guard offset >= 0, offset <= size, count >= 0, count <= size - offset else { throw invalid }
            if count == 0 { return Data() }
            if let buffered { return buffered.subdata(in: offset..<offset+count) }
            try handle.seek(toOffset: UInt64(offset))
            guard let data = try handle.read(upToCount: count), data.count == count else { throw invalid }
            metrics.bytesRead += data.count
            return data
        }

        func write(_ data: Data, at offset: Int) throws {
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
            metrics.bytesWritten += data.count
            metrics.peakScratchBytes = max(metrics.peakScratchBytes, offset + data.count)
        }

        // Read only the single fixed-width table emitted by Quartz. Never follow a
        // revision chain or infer object boundaries from arbitrary "endstream" bytes.
        func loadTable() throws -> Bool {
            let tail = try read(max(0, size - 128), min(size, 128))
            guard let marker = tail.range(of: Data("startxref".utf8), options: .backwards) else { return false }
            let fields = tail[marker.upperBound...].split(whereSeparator: PDF.isWhitespace)
            guard fields.count == 2, fields[1].elementsEqual("%%EOF".utf8),
                  let offset = Int(String(decoding: fields[0], as: UTF8.self)), offset > 0 else { return false }
            let end = size - tail.count + marker.lowerBound
            guard offset < end else { throw invalid }
            let head = try read(offset, min(end - offset, 48))
            guard head.starts(with: "xref".utf8) else { return false }
            let lines = head.split(whereSeparator: PDF.isWhitespace)
            guard lines.count >= 4, lines[1].elementsEqual("0".utf8),
                  let count = Int(String(decoding: lines[2], as: UTF8.self)), count > 0 else { return false }
            start = offset
            rows = lines[3].startIndex
            guard count <= (end-start-rows)/20, end-start <= 64 * 1024 * 1024 else { throw invalid }
            table = try read(start, end-start)
            let trailerBytes = table[(rows + count*20)...].drop(while: PDF.isWhitespace)
            guard trailerBytes.starts(with: "trailer".utf8),
                  let trailer = String(bytes: trailerBytes, encoding: .isoLatin1) else { return false }
            let entries = PDF.parseTopLevelDictEntries(in: trailer)
            guard !entries.contains(where: { ["Encrypt", "Prev", "XRefStm"].contains($0.key) }) else { return false }
            guard entries.contains(where: { $0.key == "Root" }),
                  entries.first(where: { $0.key == "Size" })?.value == String(count) else { throw invalid }

            for id in 0..<count {
                let row = rows + id*20
                guard table[row+10] == 32, table[row+16] == 32, table[row+19] == 10,
                      table[row+18] == 32 || table[row+18] == 13,
                      table[row..<row+10].allSatisfy({ (48...57).contains($0) }),
                      table[row+11..<row+16].allSatisfy({ (48...57).contains($0) }) else { throw invalid }
                if table[row+17] == 102 { continue }
                guard id > 0, table[row+17] == 110,
                      let position = Int(String(decoding: table[row..<row+10], as: UTF8.self)),
                      position > 0, position < start else { throw invalid }
                guard table[row+11..<row+16].elementsEqual("00000".utf8) else { return false }
                objects.append((id, position, start))
            }
            objects.sort { $0.offset < $1.offset }
            for i in objects.indices.dropFirst() {
                let next = objects[i].offset
                guard objects[i-1].offset < next else { throw invalid }
                objects[i-1].limit = next
            }
            return true
        }

        func skipSpace(_ bytes: Data, _ cursor: inout Int) {
            while cursor < bytes.count {
                if PDF.isWhitespace(bytes[cursor]) {
                    cursor += 1
                } else if bytes[cursor] == 37 {
                    while cursor < bytes.count, bytes[cursor] != 10, bytes[cursor] != 13 { cursor += 1 }
                } else { break }
            }
        }

        // Never consult the body of a referenced stream for an indirect length.
        func length(_ raw: String) throws -> Int {
            if let direct = Int(raw), direct > 0 { return direct }
            let parts = raw.split(whereSeparator: { $0.isWhitespace })
            guard parts.count == 3, parts[1] == "0", parts[2] == "R", let id = Int(parts[0]),
                  let object = objects.first(where: { $0.id == id }), object.limit - object.offset <= 512 else { throw invalid }
            let data = try read(object.offset, object.limit-object.offset)
            let tag = "\(id) 0 obj"
            guard data.starts(with: tag.utf8) else { throw invalid }
            var i = tag.utf8.count
            skipSpace(data, &i)
            let first = i
            while i < data.count, (48...57).contains(data[i]) { i += 1 }
            guard let value = Int(String(decoding: data[first..<i], as: UTF8.self)), value > 0 else { throw invalid }
            skipSpace(data, &i)
            guard data[i...].starts(with: "endobj".utf8) else { throw invalid }
            i += 6
            skipSpace(data, &i)
            guard i == data.count else { throw invalid }
            return value
        }

        // A second Quartz write can retain the previous LF and append another.
        // For this case insist on independent evidence of the *exact* payload
        // boundary from the TrueType directory. Never scan for an end marker.
        private func confirmsTrueTypeExtent(at payload: Int, byteCount: Int) throws -> Bool {
            guard byteCount >= 28, byteCount.isMultiple(of: 4) else { return false }
            let header = try read(payload, 12)
            guard header.starts(with: "true".utf8) || header.starts(with: [0, 1, 0, 0]) else { return false }
            let tables = Int(header[4]) * 256 + Int(header[5])
            let firstTable = 12 + 16 * tables
            guard (1...256).contains(tables), firstTable <= byteCount else { return false }
            let directory = try read(payload + 12, tables * 16)
            func number(_ index: Int) -> Int {
                directory[index..<(index + 4)].reduce(0) { $0 * 256 + Int($1) }
            }
            var last = 0
            for i in stride(from: 0, to: directory.count, by: 16) {
                let offset = number(i + 8), length = number(i + 12)
                guard offset >= firstTable, offset.isMultiple(of: 4),
                      length > 0, offset <= byteCount, length <= byteCount - offset else { return false }
                last = max(last, offset + length)
            }
            return last == byteCount
        }

        func fontPatch(_ raw: String, at payload: Int, limit: Int, insert: Int) throws {
            let n = try length(raw)
            guard n <= limit - payload, limit - payload - n <= 65536 else { throw invalid }
            let end = payload + n
            let tail = try read(end, limit-end)
            var i = 0
            let doubled = tail.starts(with: [10, 10])
            if doubled {
                guard try confirmsTrueTypeExtent(at: payload, byteCount: n) else { throw invalid }
                i = 2
            } else if tail.starts(with: [13,10]) { i = 2 }
            else if tail.first == 10 || tail.first == 13 { i = 1 }
            else {
                // Reject off-by-one lengths which counted the newline as a payload byte.
                let last = try read(end-1, 1)[0]
                guard last != 10 && last != 13 else { throw invalid }
            }
            guard tail[i...].starts(with: "endstream".utf8) else { throw invalid }
            let adjacent = i == 0
            i += 9
            guard i < tail.count, PDF.isWhitespace(tail[i]) || tail[i] == 37 else { throw invalid }
            skipSpace(tail, &i)
            guard tail[i...].starts(with: "endobj".utf8) else { throw invalid }
            i += 6
            skipSpace(tail, &i)
            guard i == tail.count else { throw invalid }
            patches.append(Patch(range: insert..<insert, replacement: Data("/Length \(n) ".utf8)))
            if doubled {
                // Keep the byte count stable while making the two bytes one CRLF.
                patches.append(Patch(range: end..<(end + 2), replacement: Data([13, 10])))
            }
            if adjacent { patches.append(Patch(range: end..<end, replacement: Data([10]))) }
        }

        // Find the end of a dictionary without mistaking a literal, hex string or
        // comment for a delimiter. Prefixes grow only until this dictionary ends.
        func dictionaryEnd(_ data: Data, from begin: Int) -> Int? {
            var i = begin, depth = 0, literal = 0
            while i < data.count {
                let byte = data[i]
                i += 1
                if literal > 0 {
                    if byte == 92 { i += 1 }
                    else if byte == 40 { literal += 1 }
                    else if byte == 41 { literal -= 1 }
                } else if byte == 40 { literal = 1 }
                else if byte == 37 {
                    while i < data.count, data[i] != 10, data[i] != 13 { i += 1 }
                } else if byte == 47, i < data.count, data[i] == 66 || data[i] == 76 {
                    // A signature or linearization key can also be in a nested dictionary.
                    // Ignore the same spelling inside a comment, string or stream payload.
                    if data[i...].starts(with: "ByteRange".utf8) || data[i...].starts(with: "Linearized".utf8) {
                        return begin
                    }
                } else if byte == 60, i < data.count {
                    if data[i] == 60 { depth += 1; i += 1 }
                    else {
                        while i < data.count, data[i] != 62 { i += 1 }
                        i += 1
                    }
                } else if byte == 62, i < data.count, data[i] == 62 {
                    depth -= 1
                    i += 1
                    if depth == 0 { return i }
                }
            }
            return nil
        }

        func inspect(_ id: Int, offset: Int, limit: Int) throws -> Bool {
            let cap = min(4 * 1024 * 1024, limit-offset)
            var head = try read(offset, min(512, cap))
            let tag = "\(id) 0 obj"
            guard head.starts(with: tag.utf8) else { throw invalid }
            var begin = tag.utf8.count
            skipSpace(head, &begin)
            guard head[begin...].starts(with: "<<".utf8) else { return true }
            var end = dictionaryEnd(head, from: begin)
            while end == nil, head.count < cap {
                head.append(try read(offset + head.count, min(head.count, cap - head.count)))
                end = dictionaryEnd(head, from: begin)
            }
            guard let end else { throw invalid }
            guard end != begin else { return false }
            let dict = head[begin..<end]
            guard dict.range(of: Data("/FreeText".utf8)) != nil || dict.range(of: Data("/Length1".utf8)) != nil else { return true }
            guard let string = String(bytes: dict, encoding: .isoLatin1) else { throw invalid }
            let entries = PDF.parseTopLevelDictEntries(in: string)
            if let length1 = entries.first(where: { $0.key == "Length1" }), !entries.contains(where: { $0.key == "Length" }) {
                if head.count < min(end + 512, cap) {
                    head.append(try read(offset + head.count, min(end + 512, cap) - head.count))
                }
                var i = end
                skipSpace(head, &i)
                guard head[i...].starts(with: "stream".utf8) else { return true }
                guard entries.count == 1 else { throw invalid }
                i += 6
                if head[i...].starts(with: [13, 10]) { i += 2 }
                else if i < head.count, head[i] == 10 { i += 1 }
                else { throw invalid }
                try fontPatch(length1.value, at: offset + i, limit: limit, insert: offset + end - 2)
            } else if entries.contains(where: { $0.key == "Subtype" && $0.value == "/FreeText" }),
                      let da = entries.first(where: { $0.key == "DA" }), da.value.first == "/" {
                guard entries.filter({ $0.key == "DA" }).count == 1,
                      let text = PDFKitSaveRepair.appearanceString(da.value) else { throw invalid }
                let local = (begin + da.valueRange.lowerBound)..<(begin + da.valueRange.upperBound)
                guard local.upperBound <= end, head[local].elementsEqual(da.value.utf8) else { throw invalid }
                var replacement = Data(text.utf8)
                if replacement.count < local.count {
                    replacement.append(Data(repeating: 32, count: local.count - replacement.count))
                }
                let range = (offset + local.lowerBound)..<(offset + local.upperBound)
                patches.append(Patch(range: range, replacement: replacement))
            }
            return true
        }

        func repair() throws {
            // A few MiB can contain tens of thousands of short objects. Read once
            // and dismiss files without either target before walking the table.
            // A match here is only a hint. Only dictionary values authorize edits.
            if size <= 8 * 1024 * 1024 {
                let input = try read(0, size)
                guard input.range(of: Data("/FreeText".utf8)) != nil ||
                      input.range(of: Data("/Length1".utf8)) != nil else { return }
                buffered = input
            }
            guard try loadTable() else { return }
            for object in objects {
                guard try inspect(object.id, offset: object.offset, limit: object.limit) else { return }
            }
            guard !patches.isEmpty else { return }
            var cursor = 0
            for patch in patches {
                guard patch.range.lowerBound >= cursor, patch.range.upperBound <= start,
                      patch.replacement.count >= patch.range.count else { throw invalid }
                cursor = patch.range.upperBound
            }
            var growth = 0
            var index = 0
            for object in objects {
                if growth > 0 {
                    let slot = rows + object.id * 20
                    guard object.offset + growth < 10_000_000_000 else { throw invalid }
                    table.replaceSubrange(slot..<slot+10, with: String(format: "%010lld", object.offset+growth).utf8)
                }
                while index < patches.count, patches[index].range.upperBound <= object.limit {
                    let patch = patches[index]
                    growth += patch.replacement.count - patch.range.count
                    index += 1
                }
            }

            // No writes before all targets and offsets have been checked. DA patches
            // normally fit their original slots. Move only the suffix that actually
            // shifts, from right to left so each read precedes any overlapping write.
            if growth > 0 {
                table.append(Data("startxref\n\(start + growth)\n%%EOF\n".utf8))
                try write(table, at: start + growth)
                try handle.truncate(atOffset: UInt64(start + growth + table.count))
            }
            var upper = start
            for patch in patches.reversed() {
                while growth > 0, upper > patch.range.upperBound {
                    let lower = max(patch.range.upperBound, upper - 1024 * 1024)
                    try write(read(lower, upper-lower), at: lower + growth)
                    upper = lower
                }
                growth -= patch.replacement.count - patch.range.count
                try write(patch.replacement, at: patch.range.lowerBound + growth)
                upper = patch.range.lowerBound
            }
            metrics.patches = patches.count
        }
    }
}
