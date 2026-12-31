import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import PDFKit
import zlib
import os

nonisolated extension PDFContentStreamEditor {

    // MARK: - Lightweight Content-Stream Tokenizer

    struct StreamToken {
        enum Kind { case word, number, name, literal, array, dict, inlineImage }
        let kind: Kind
        let range: Range<Int>

        func string(in bytes: [UInt8]) -> String? {
            String(bytes: bytes[range], encoding: .isoLatin1)
        }

        func number(in bytes: [UInt8]) -> CGFloat? {
            guard kind == .number, let s = string(in: bytes), let d = Double(s) else { return nil }
            return CGFloat(d)
        }

        /// A `/Name` token's text without its leading slash, or `nil` for any other kind.
        func nameValue(in bytes: [UInt8]) -> String? {
            guard kind == .name, let s = string(in: bytes) else { return nil }
            return s.hasPrefix("/") ? String(s.dropFirst()) : s
        }
    }

    static func isWhitespace(_ b: UInt8) -> Bool {
        b == 0 || b == 9 || b == 10 || b == 12 || b == 13 || b == 32
    }

    static func isDelimiter(_ b: UInt8) -> Bool {
        b == 40 || b == 41 || b == 60 || b == 62 || b == 91 || b == 93 || b == 123 || b == 125 || b == 47 || b == 37
    }

    static func tokenizeContentStream(_ data: Data) -> [StreamToken] {
        data.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            return tokenizeContentStreamBuffer(buf)
        }
    }

    static func tokenizeContentStream(_ bytes: [UInt8]) -> [StreamToken] {
        bytes.withUnsafeBufferPointer { tokenizeContentStreamBuffer($0) }
    }

    static func tokenizeContentStreamBuffer(_ bytes: UnsafeBufferPointer<UInt8>) -> [StreamToken] {
        var tokens: [StreamToken] = []
        let n = bytes.count
        var i = 0

        while i < n {
            let b = bytes[i]
            if isWhitespace(b) {
                i += 1
                continue
            }
            if b == 37 { // % comment
                while i < n && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
                continue
            }
            if b == 47 { // /Name
                let start = i
                i += 1
                while i < n && !isWhitespace(bytes[i]) && !isDelimiter(bytes[i]) { i += 1 }
                tokens.append(StreamToken(kind: .name, range: start..<i))
                continue
            }
            if b == 40 { // (literal string)
                let start = i
                i += 1
                var depth = 1
                while i < n && depth > 0 {
                    if bytes[i] == 92 { // backslash escape
                        i += 2
                        continue
                    }
                    if bytes[i] == 40 { depth += 1 }
                    else if bytes[i] == 41 { depth -= 1 }
                    i += 1
                }
                tokens.append(StreamToken(kind: .literal, range: start..<min(n, i)))
                continue
            }
            if b == 60 { // << dict >> or <hex>
                let start = i
                if i + 1 < n && bytes[i + 1] == 60 {
                    i += 2
                    var depth = 1
                    while i < n && depth > 0 {
                        if bytes[i] == 37 {
                            while i < n && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
                        } else if i + 1 < n && bytes[i] == 60 && bytes[i + 1] == 60 {
                            depth += 1; i += 2
                        } else if i + 1 < n && bytes[i] == 62 && bytes[i + 1] == 62 {
                            depth -= 1; i += 2
                        } else if bytes[i] == 40 {
                            i += 1
                            var sd = 1
                            while i < n && sd > 0 {
                                if bytes[i] == 92 { i += 2; continue }
                                if bytes[i] == 40 { sd += 1 } else if bytes[i] == 41 { sd -= 1 }
                                i += 1
                            }
                        } else {
                            i += 1
                        }
                    }
                    tokens.append(StreamToken(kind: .dict, range: start..<min(n, i)))
                } else {
                    i += 1
                    while i < n && bytes[i] != 62 { i += 1 }
                    if i < n { i += 1 }
                    tokens.append(StreamToken(kind: .literal, range: start..<min(n, i)))
                }
                continue
            }
            if b == 91 { // [ array ]
                let start = i
                i += 1
                var depth = 1
                while i < n && depth > 0 {
                    if bytes[i] == 37 {
                        while i < n && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
                        continue
                    } else if bytes[i] == 91 { depth += 1 }
                    else if bytes[i] == 93 { depth -= 1 }
                    else if bytes[i] == 40 {
                        i += 1
                        var sd = 1
                        while i < n && sd > 0 {
                            if bytes[i] == 92 { i += 2; continue }
                            if bytes[i] == 40 { sd += 1 } else if bytes[i] == 41 { sd -= 1 }
                            i += 1
                        }
                        continue
                    }
                    i += 1
                }
                tokens.append(StreamToken(kind: .array, range: start..<min(n, i)))
                continue
            }
            if b == 93 || b == 62 || b == 41 || b == 123 || b == 125 {
                i += 1
                continue
            }

            let start = i
            while i < n && !isWhitespace(bytes[i]) && !isDelimiter(bytes[i]) { i += 1 }
            let slice = bytes[start..<i]
            if slice.count == 2 && slice.first == 66 && slice.last == 73 { // BI ... ID ... EI inline image
                while i + 1 < n {
                    if isWhitespace(bytes[i]) && bytes[i + 1] == 69 && i + 2 < n && bytes[i + 2] == 73 &&
                        (i + 3 >= n || isWhitespace(bytes[i + 3]) || isDelimiter(bytes[i + 3])) {
                        i += 3
                        break
                    }
                    i += 1
                }
                tokens.append(StreamToken(kind: .inlineImage, range: start..<min(n, i)))
                continue
            }
            let isNumeric = slice.allSatisfy { ($0 >= 48 && $0 <= 57) || $0 == 46 || $0 == 43 || $0 == 45 }
                && slice.contains(where: { $0 >= 48 && $0 <= 57 })
            tokens.append(StreamToken(kind: isNumeric ? .number : .word, range: start..<i))
        }
        return tokens
    }

    // MARK: - Incremental PDF XRef / Object Parser & Writer

    enum XRefEntry {
        case inUse(offset: Int, gen: Int)
        case compressed(objStm: Int, index: Int)
    }

    struct PDFIncrementalFile {
        let data: Data
        let cacheHandle: DocumentCacheHandle?
        var entries: [Int: XRefEntry] = [:]
        private var resolvingObjects = Set<Int>()
        var extraObjectBodies: [Int: Data] = [:]
        var objStmCache: [Int: [Int: Data]] = [:]
        var pageObjByIndex: [Int: Int] = [:]
        var prevStartXRef: Int = 0
        var trailerSize: Int = 0
        var rootObjNum: Int?
        var infoObjNum: Int?
        var idEntry: String?
        var usesXRefStream: Bool = false
        var isEncrypted: Bool = false
        var totalPageCount: Int = 0
        private var didSeedFromCache: Bool = false

        init(data: Data, cacheHandle: DocumentCacheHandle? = nil) {
            self.data = data
            self.cacheHandle = cacheHandle
        }

        mutating func flushUpdatesToCache() {
            guard let cacheHandle, !isEncrypted, rootObjNum != nil, trailerSize > 0 else { return }
            if didSeedFromCache {
                cacheHandle.mergeResolved(
                    baseByteCount: data.count,
                    startXRef: prevStartXRef,
                    pageObjByIndex: pageObjByIndex,
                    totalPageCount: totalPageCount,
                    objStmCache: objStmCache
                )
            } else {
                cacheHandle.storeXRef(CachedXRefState(
                    baseByteCount: data.count,
                    prevStartXRef: prevStartXRef,
                    entries: entries,
                    objStmCache: objStmCache,
                    trailerSize: trailerSize,
                    rootObjNum: rootObjNum,
                    infoObjNum: infoObjNum,
                    idEntry: idEntry,
                    usesXRefStream: usesXRefStream,
                    isEncrypted: isEncrypted,
                    totalPageCount: totalPageCount,
                    pageObjByIndex: pageObjByIndex
                ))
                didSeedFromCache = true
            }
        }

        private static func extractStartXRef(in data: Data) -> Int? {
            let count = data.count
            guard count > 0 else { return nil }
            let tailStart = max(0, count - 2048)
            return data.withUnsafeBytes { raw in
                let buf = raw.bindMemory(to: UInt8.self)
                guard let tailStr = String(bytes: buf[tailStart..<count], encoding: .isoLatin1),
                      let startRange = tailStr.range(of: "startxref", options: .backwards) else {
                    return nil
                }
                let afterStart = tailStr[startRange.upperBound...]
                let nums = afterStart.split(whereSeparator: { $0.isWhitespace })
                guard let firstNum = nums.first else { return nil }
                return Int(firstNum)
            }
        }

        mutating func parseLatestXRef() -> Bool {
            guard let offset = Self.extractStartXRef(in: data) else { return false }
            prevStartXRef = offset

            if let cached = cacheHandle?.cachedXRef(baseByteCount: data.count, startXRef: offset) {
                entries = cached.entries
                objStmCache = cached.objStmCache
                trailerSize = cached.trailerSize
                rootObjNum = cached.rootObjNum
                infoObjNum = cached.infoObjNum
                idEntry = cached.idEntry
                usesXRefStream = cached.usesXRefStream
                isEncrypted = cached.isEncrypted
                totalPageCount = cached.totalPageCount
                pageObjByIndex = cached.pageObjByIndex
                didSeedFromCache = true
                return !isEncrypted && rootObjNum != nil && trailerSize > 0
            }

            var visited: Set<Int> = []
            var nextOffset: Int? = offset
            var isFirstTrailer = true
            let totalBytes = data.count

            while let off = nextOffset, !visited.contains(off), off >= 0, off < totalBytes {
                visited.insert(off)
                let step = data.withUnsafeBytes { raw -> (isClassic: Bool, pos: Int) in
                    let buf = raw.bindMemory(to: UInt8.self)
                    var pos = off
                    while pos < totalBytes && (buf[pos] == 32 || buf[pos] == 9 || buf[pos] == 10 || buf[pos] == 13) {
                        pos += 1
                    }
                    return (Self.matchLiteral("xref", at: pos, in: buf), pos)
                }
                if step.isClassic {
                    let (ok, prev) = parseClassicXRefAndTrailer(at: step.pos, captureTopTrailer: isFirstTrailer)
                    guard ok else { return false }
                    isFirstTrailer = false
                    nextOffset = prev
                } else {
                    if isFirstTrailer { usesXRefStream = true }
                    let (ok, prev) = parseXRefStreamObject(at: step.pos, captureTopTrailer: isFirstTrailer)
                    guard ok else { return false }
                    isFirstTrailer = false
                    nextOffset = prev
                }
            }

            if nextOffset != nil || isEncrypted || rootObjNum == nil || trailerSize <= 0 || trailerSize > Int(Int32.max) {
                return false
            }
            flushUpdatesToCache()
            return true
        }

        private static func matchLiteral(_ s: String, at pos: Int, in buf: UnsafeBufferPointer<UInt8>) -> Bool {
            let target = Array(s.utf8)
            guard pos + target.count <= buf.count else { return false }
            for k in 0..<target.count where buf[pos + k] != target[k] { return false }
            return true
        }

        private static func findKeyword(_ kw: String, startingAt pos: Int, limit: Int? = nil, in buf: UnsafeBufferPointer<UInt8>) -> Int? {
            let target = Array(kw.utf8)
            let targetLen = target.count
            guard targetLen > 0 else { return nil }
            let maxEnd = min(buf.count, limit ?? buf.count)
            guard pos >= 0 && pos <= maxEnd - targetLen else { return nil }
            let first = target[0]
            let scanLimit = maxEnd - targetLen
            var i = pos
            while i <= scanLimit {
                if buf[i] == first {
                    var ok = true
                    for k in 1..<targetLen where buf[i + k] != target[k] { ok = false; break }
                    if ok { return i }
                }
                i += 1
            }
            return nil
        }

        @inline(__always)
        private static func parseASCIIInt(in buf: UnsafeBufferPointer<UInt8>, cursor: inout Int, end: Int) -> Int? {
            while cursor < end && (buf[cursor] == 32 || buf[cursor] == 9) {
                cursor += 1
            }
            guard cursor < end, buf[cursor] >= 48 && buf[cursor] <= 57 else { return nil }
            var val = 0
            while cursor < end {
                let c = buf[cursor]
                if c >= 48 && c <= 57 {
                    guard val <= (Int.max - Int(c - 48)) / 10 else { return nil }
                    val = val * 10 + Int(c - 48)
                    cursor += 1
                } else {
                    break
                }
            }
            return val
        }

        private mutating func parseClassicXRefAndTrailer(at pos: Int, captureTopTrailer: Bool) -> (ok: Bool, prev: Int?) {
            let parsed = data.withUnsafeBytes { raw -> (trailerOffset: Int?, newEntries: [(Int, XRefEntry)], trailerDict: String?) in
                let buf = raw.bindMemory(to: UInt8.self)
                guard let trailerOffset = Self.findKeyword("trailer", startingAt: pos, in: buf) else {
                    return (nil, [], nil)
                }

                var collected: [(Int, XRefEntry)] = []
                collected.reserveCapacity(min(8192, max(64, (trailerOffset - pos) / 20)))

                var cursor = pos + 4
                // Advance past the rest of the "xref" line
                while cursor < trailerOffset && buf[cursor] != 10 && buf[cursor] != 13 { cursor += 1 }

                while cursor < trailerOffset {
                    while cursor < trailerOffset && (buf[cursor] == 10 || buf[cursor] == 13 || buf[cursor] == 32 || buf[cursor] == 9) {
                        cursor += 1
                    }
                    guard cursor < trailerOffset else { break }

                    var lineScan = cursor
                    if let startNum = Self.parseASCIIInt(in: buf, cursor: &lineScan, end: trailerOffset),
                       let count = Self.parseASCIIInt(in: buf, cursor: &lineScan, end: trailerOffset) {
                        while lineScan < trailerOffset && buf[lineScan] != 10 && buf[lineScan] != 13 { lineScan += 1 }
                        cursor = lineScan

                        guard count <= trailerOffset - cursor, startNum <= Int.max - count else { return (nil, [], nil) }
                        for k in 0..<count {
                            while cursor < trailerOffset && (buf[cursor] == 10 || buf[cursor] == 13 || buf[cursor] == 32 || buf[cursor] == 9) {
                                cursor += 1
                            }
                            guard cursor < trailerOffset else { return (nil, [], nil) }
                            var eScan = cursor
                            if let off = Self.parseASCIIInt(in: buf, cursor: &eScan, end: trailerOffset),
                               let gen = Self.parseASCIIInt(in: buf, cursor: &eScan, end: trailerOffset) {
                                while eScan < trailerOffset && (buf[eScan] == 32 || buf[eScan] == 9) { eScan += 1 }
                                if eScan < trailerOffset && buf[eScan] == 110 && off > 0 { // 'n'
                                    collected.append((startNum + k, .inUse(offset: off, gen: gen)))
                                }
                            }
                            while cursor < trailerOffset && buf[cursor] != 10 && buf[cursor] != 13 { cursor += 1 }
                        }
                    } else {
                        while cursor < trailerOffset && buf[cursor] != 10 && buf[cursor] != 13 { cursor += 1 }
                    }
                }

                let dictSearchEnd = min(buf.count, trailerOffset + 65536)
                let trailerChunk = String(bytes: buf[trailerOffset..<dictSearchEnd], encoding: .isoLatin1)
                let dict = trailerChunk.flatMap { extractFirstDictString(in: $0) }
                return (trailerOffset, collected, dict)
            }

            guard parsed.trailerOffset != nil, let dict = parsed.trailerDict else { return (false, nil) }
            for (objNum, entry) in parsed.newEntries where entries[objNum] == nil {
                entries[objNum] = entry
            }

            if captureTopTrailer {
                if hasTopLevelDictKey("Encrypt", in: dict) { isEncrypted = true; return (false, nil) }
                trailerSize = parseInt(forKey: "Size", in: dict) ?? 0
                rootObjNum = parseRef(forKey: "Root", in: dict)
                infoObjNum = parseRef(forKey: "Info", in: dict)
                idEntry = parseArrayValue(forKey: "ID", in: dict)
            }
            // ISO 32000-1 §7.5.8.4: Hybrid-reference PDFs store `/ObjStm` compressed objects in a companion XRef stream.
            if let xrefStmOffset = parseInt(forKey: "XRefStm", in: dict), xrefStmOffset > 0 {
                _ = parseXRefStreamObject(at: xrefStmOffset, captureTopTrailer: false)
            }
            return (true, parseInt(forKey: "Prev", in: dict))
        }

        private mutating func parseXRefStreamObject(at pos: Int, captureTopTrailer: Bool) -> (ok: Bool, prev: Int?) {
            guard let objBody = readIndirectObject(at: pos),
                  let dictRange = topLevelDictionaryRange(in: objBody),
                  let dictStr = String(bytes: objBody[dictRange], encoding: .isoLatin1),
                  parseNameValue(forKey: "Type", in: dictStr) == "XRef" else {
                return (false, nil)
            }

            if captureTopTrailer {
                if hasTopLevelDictKey("Encrypt", in: dictStr) { isEncrypted = true; return (false, nil) }
                trailerSize = parseInt(forKey: "Size", in: dictStr) ?? 0
                rootObjNum = parseRef(forKey: "Root", in: dictStr)
                infoObjNum = parseRef(forKey: "Info", in: dictStr)
                idEntry = parseArrayValue(forKey: "ID", in: dictStr)
            }

            guard let rawStream = decompressStreamObject(
                objBody,
                dictStr: dictStr,
                resolvedLength: resolveIntValue(forKey: "Length", in: dictStr),
                resolvedDecodeParms: resolveDictValue(forKey: "DecodeParms", in: dictStr),
                resolvedFilters: resolveFilterNames(in: dictStr)
            ) else {
                return (false, nil)
            }

            let w = parseIntArray(forKey: "W", in: dictStr) ?? []
            guard w.count == 3, w.allSatisfy({ (0...8).contains($0) }) else { return (false, nil) }
            let strideLen = w[0] + w[1] + w[2]
            guard strideLen > 0 else { return (false, nil) }

            let size = parseInt(forKey: "Size", in: dictStr) ?? 0
            guard size > 0, size <= Int(Int32.max) else { return (false, nil) }
            let parsedIndex = parseIntArray(forKey: "Index", in: dictStr)
            guard parsedIndex != nil || !hasTopLevelDictKey("Index", in: dictStr) else { return (false, nil) }
            let indexArr = parsedIndex ?? [0, size]
            guard !indexArr.isEmpty, indexArr.count.isMultiple(of: 2) else { return (false, nil) }
            var remaining = rawStream.count / strideLen
            for i in stride(from: 0, to: indexArr.count, by: 2) {
                let start = indexArr[i], count = indexArr[i + 1]
                guard start >= 0, start <= size, count >= 0, count <= size - start,
                      count <= remaining else { return (false, nil) }
                remaining -= count
            }
            let valid = rawStream.withUnsafeBytes { raw -> Bool in
                let sBytes = raw.bindMemory(to: UInt8.self)
                @inline(__always)
                func readUInt(_ count: Int, at offset: Int) -> Int {
                    var val = 0
                    for k in 0..<count {
                        val = (val << 8) | Int(sBytes[offset + k])
                    }
                    return val
                }

                var streamCursor = 0
                var pairIdx = 0
                while pairIdx + 1 < indexArr.count {
                    let startObj = indexArr[pairIdx]
                    let count = indexArr[pairIdx + 1]
                    for k in 0..<count {
                        guard streamCursor + strideLen <= sBytes.count else { return false }
                        let type = w[0] == 0 ? 1 : readUInt(w[0], at: streamCursor)
                        let f2 = w[1] == 0 ? 0 : readUInt(w[1], at: streamCursor + w[0])
                        let f3 = w[2] == 0 ? 0 : readUInt(w[2], at: streamCursor + w[0] + w[1])
                        guard type >= 0, f2 >= 0, f3 >= 0 else { return false }
                        let objNum = startObj + k
                        if entries[objNum] == nil {
                            if type == 1 && f2 > 0 {
                                entries[objNum] = .inUse(offset: f2, gen: f3)
                            } else if type == 2 {
                                entries[objNum] = .compressed(objStm: f2, index: f3)
                            }
                        }
                        streamCursor += strideLen
                    }
                    pairIdx += 2
                }
                return true
            }
            guard valid else { return (false, nil) }

            return (true, parseInt(forKey: "Prev", in: dictStr))
        }

        mutating func objectBody(objNum: Int) -> Data? {
            if let extra = extraObjectBodies[objNum] {
                return extra
            }
            guard let entry = entries[objNum], resolvingObjects.count < 64,
                  resolvingObjects.insert(objNum).inserted else { return nil }
            defer { resolvingObjects.remove(objNum) }
            switch entry {
            case .inUse(let offset, _):
                return readIndirectObject(at: offset)
            case .compressed(let objStmNum, _):
                if let cached = objStmCache[objStmNum]?[objNum] {
                    return cached
                }
                guard case .inUse = entries[objStmNum],
                      let stmBody = objectBody(objNum: objStmNum),
                      let dictRange = topLevelDictionaryRange(in: stmBody),
                      let dictStr = String(bytes: stmBody[dictRange], encoding: .isoLatin1),
                      let firstOff = parseInt(forKey: "First", in: dictStr),
                      let count = parseInt(forKey: "N", in: dictStr),
                      let rawStm = decompressStreamObject(
                        stmBody,
                        dictStr: dictStr,
                        resolvedLength: resolveIntValue(forKey: "Length", in: dictStr),
                        resolvedDecodeParms: resolveDictValue(forKey: "DecodeParms", in: dictStr),
                        resolvedFilters: resolveFilterNames(in: dictStr)
                      ) else {
                    return nil
                }
                guard firstOff >= 0, firstOff <= rawStm.count, count >= 0, count <= firstOff / 2 else { return nil }
                let headerData = rawStm.prefix(firstOff)
                let headerTokens = (String(data: headerData, encoding: .isoLatin1) ?? "").split(whereSeparator: { $0.isWhitespace })
                var pairs: [(obj: Int, start: Int)] = []
                guard count <= headerTokens.count / 2 else { return nil }
                pairs.reserveCapacity(count)
                for k in 0..<count {
                    guard k * 2 + 1 < headerTokens.count,
                          let o = Int(headerTokens[k * 2]),
                          let off = Int(headerTokens[k * 2 + 1]), o >= 0, off >= 0,
                          off <= rawStm.count - firstOff else { return nil }
                    pairs.append((o, firstOff + off))
                }
                var map: [Int: Data] = [:]
                map.reserveCapacity(pairs.count)
                for (idx, p) in pairs.enumerated() {
                    let end = (idx + 1 < pairs.count) ? pairs[idx + 1].start : rawStm.count
                    if p.start < end && end <= rawStm.count {
                        map[p.obj] = rawStm.subdata(in: p.start..<end)
                    }
                }
                objStmCache[objStmNum] = map
                return map[objNum]
            }
        }

        private static func findTopLevelDictRangeInBuffer(_ buf: UnsafeBufferPointer<UInt8>, startingAt startPos: Int, maxScanBytes: Int = 524288) -> Range<Int>? {
            let n = min(buf.count, startPos + maxScanBytes)
            var i = startPos
            while i < n && (buf[i] == 32 || buf[i] == 9 || buf[i] == 10 || buf[i] == 13 || buf[i] == 12 || buf[i] == 0) {
                i += 1
            }
            guard i + 1 < n && buf[i] == 60 && buf[i + 1] == 60 else { return nil }
            let dictStart = i
            i += 2
            var depth = 1
            while i < n && depth > 0 {
                let b = buf[i]
                if b == 40 { // literal string
                    i += 1
                    var strDepth = 1
                    while i < n && strDepth > 0 {
                        if buf[i] == 92 { i += 2; continue }
                        if buf[i] == 40 { strDepth += 1 }
                        else if buf[i] == 41 { strDepth -= 1 }
                        i += 1
                    }
                    continue
                }
                if i + 1 < n && b == 60 && buf[i + 1] == 60 {
                    depth += 1; i += 2; continue
                }
                if i + 1 < n && b == 62 && buf[i + 1] == 62 {
                    depth -= 1; i += 2; continue
                }
                i += 1
            }
            guard depth == 0 else { return nil }
            return dictStart..<i
        }

        private enum IndirectObjectScanResult {
            case resolved(Range<Int>)
            case needsIndirectLength(bodyStart: Int, dataStart: Int, dictStr: String)
            case notFound
        }

        private mutating func readIndirectObject(at offset: Int) -> Data? {
            let total = data.count
            guard offset >= 0 && offset < total else { return nil }
            let scanResult: IndirectObjectScanResult = data.withUnsafeBytes { raw in
                let buf = raw.bindMemory(to: UInt8.self)
                guard let objHeaderEnd = Self.findKeyword("obj", startingAt: offset, limit: offset + 96, in: buf)
                    ?? Self.findKeyword("obj", startingAt: offset, in: buf) else {
                    return .notFound
                }
                var bodyStart = objHeaderEnd + 3
                while bodyStart < total && (buf[bodyStart] == 32 || buf[bodyStart] == 10 || buf[bodyStart] == 13) {
                    bodyStart += 1
                }

                // Locate dictionary end in bytes without decoding 4 KB strings per non-stream object
                if let dictRange = Self.findTopLevelDictRangeInBuffer(buf, startingAt: bodyStart) {
                    var afterDict = dictRange.upperBound
                    while afterDict < total && (buf[afterDict] == 32 || buf[afterDict] == 9 || buf[afterDict] == 10 || buf[afterDict] == 13 || buf[afterDict] == 12) {
                        afterDict += 1
                    }
                    if Self.matchLiteral("stream", at: afterDict, in: buf) {
                        var dataStart = afterDict + 6
                        if dataStart < total && buf[dataStart] == 13 { dataStart += 1 }
                        if dataStart < total && buf[dataStart] == 10 { dataStart += 1 }
                        let dictStr = String(bytes: buf[dictRange], encoding: .isoLatin1) ?? ""
                        if let len = parseInt(forKey: "Length", in: dictStr) {
                            let streamEnd = dataStart + min(total - dataStart, max(0, len))
                            if let endObj = Self.findKeyword("endobj", startingAt: streamEnd, in: buf) {
                                return .resolved(bodyStart..<endObj)
                            }
                        } else if hasTopLevelDictKey("Length", in: dictStr) {
                            return .needsIndirectLength(bodyStart: bodyStart, dataStart: dataStart, dictStr: dictStr)
                        } else if let endStream = Self.findKeyword("endstream", startingAt: dataStart, in: buf),
                                  let endObj = Self.findKeyword("endobj", startingAt: endStream, in: buf) {
                            return .resolved(bodyStart..<endObj)
                        }
                    }
                    if let endObj = Self.findKeyword("endobj", startingAt: afterDict, in: buf) {
                        return .resolved(bodyStart..<endObj)
                    }
                }

                if let endObj = Self.findKeyword("endobj", startingAt: bodyStart, in: buf) {
                    return .resolved(bodyStart..<endObj)
                }
                return .notFound
            }

            switch scanResult {
            case .resolved(let sliceRange):
                return data.subdata(in: sliceRange)
            case .needsIndirectLength(let bodyStart, let dataStart, let dictStr):
                let resolvedLen = parseDirectOrIndirectLength(in: dictStr, offsetStart: bodyStart)
                let sliceRange: Range<Int>? = data.withUnsafeBytes { raw in
                    let buf = raw.bindMemory(to: UInt8.self)
                    if let len = resolvedLen {
                        let streamEnd = dataStart + min(total - dataStart, max(0, len))
                        if let endObj = Self.findKeyword("endobj", startingAt: streamEnd, in: buf) {
                            return bodyStart..<endObj
                        }
                    }
                    if let endStream = Self.findKeyword("endstream", startingAt: dataStart, in: buf),
                       let endObj = Self.findKeyword("endobj", startingAt: endStream, in: buf) {
                        return bodyStart..<endObj
                    }
                    if let endObj = Self.findKeyword("endobj", startingAt: dataStart, in: buf) {
                        return bodyStart..<endObj
                    }
                    return nil
                }
                guard let sliceRange else { return nil }
                return data.subdata(in: sliceRange)
            case .notFound:
                return nil
            }
        }

        private mutating func parseDirectOrIndirectLength(in dict: String, offsetStart: Int) -> Int? {
            if let direct = parseInt(forKey: "Length", in: dict) { return direct }
            if let refNum = parseRef(forKey: "Length", in: dict),
               let entry = entries[refNum] {
                switch entry {
                case .inUse(let lenOffset, _):
                    return readDirectIntObject(at: lenOffset)
                case .compressed:
                    if let body = objectBody(objNum: refNum),
                       let s = String(data: body, encoding: .isoLatin1) {
                        return s.split(whereSeparator: { $0.isWhitespace }).first.flatMap { Int($0) }
                    }
                }
            }
            return nil
        }

        private func readDirectIntObject(at offset: Int) -> Int? {
            let total = data.count
            guard offset >= 0 && offset < total else { return nil }
            return data.withUnsafeBytes { raw in
                let buf = raw.bindMemory(to: UInt8.self)
                guard let objEnd = Self.findKeyword("obj", startingAt: offset, limit: offset + 64, in: buf) else {
                    return nil
                }
                var cursor = objEnd + 3
                while cursor < total && (buf[cursor] == 32 || buf[cursor] == 9 || buf[cursor] == 10 || buf[cursor] == 13) {
                    cursor += 1
                }
                return Self.parseASCIIInt(in: buf, cursor: &cursor, end: min(total, cursor + 32))
            }
        }

        mutating func resolveIntValue(forKey key: String, in dict: String) -> Int? {
            if let direct = parseInt(forKey: key, in: dict) { return direct }
            guard let refNum = parseRef(forKey: key, in: dict),
                  let body = objectBody(objNum: refNum),
                  let str = String(data: body, encoding: .isoLatin1) else {
                return nil
            }
            return str.split(whereSeparator: { $0.isWhitespace }).first.flatMap { Int($0) }
        }

        mutating func resolveDictValue(forKey key: String, in dict: String) -> String? {
            if let inline = extractDictValue(forKey: key, in: dict) {
                return inline
            }
            if let arrStr = parseArrayValue(forKey: key, in: dict),
               let firstDict = extractFirstDictString(in: arrStr) {
                return firstDict
            }
            if let refNum = parseRef(forKey: key, in: dict),
               let body = objectBody(objNum: refNum),
               let dRange = topLevelDictionaryRange(in: body) {
                return String(bytes: body[dRange], encoding: .isoLatin1)
            }
            return nil
        }

        mutating func resolveFilterNames(in dict: String) -> [String] {
            let direct = parseFilterNames(in: dict)
            if !direct.isEmpty { return direct }
            guard let refNum = parseRef(forKey: "Filter", in: dict),
                  let body = objectBody(objNum: refNum),
                  let str = String(data: body, encoding: .isoLatin1) else {
                return []
            }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = trimmed as NSString
            guard let rx = cachedRegex("/([A-Za-z0-9_#]+)") else { return [] }
            return rx.matches(in: trimmed, range: NSRange(location: 0, length: ns.length)).map {
                ns.substring(with: $0.range(at: 1))
            }
        }

        /// Page indices depend on the entire count. A leading number followed by
        /// another reference, extra tokens or a stale generation is not a count.
        private mutating func indirectPageCount(_ reference: String) -> Int? {
            func tokens(_ bytes: Data) -> [String] {
                var result: [String] = []
                var i = bytes.startIndex
                while i < bytes.endIndex {
                    if isWhitespace(bytes[i]) { i += 1; continue }
                    if bytes[i] == 37 {
                        while i < bytes.endIndex && bytes[i] != 10 && bytes[i] != 13 { i += 1 }
                        continue
                    }
                    // A bad reference can point to a large non-integer object.
                    // Reject it without splitting or decoding the entire object.
                    guard result.count < 3 else { return [] }
                    let start = i
                    while i < bytes.endIndex && !isWhitespace(bytes[i]) && bytes[i] != 37 {
                        guard i - start < 32 else { return [] }
                        i += 1
                    }
                    result.append(String(decoding: bytes[start..<i], as: UTF8.self))
                }
                return result
            }
            let ref = tokens(Data(reference.utf8))
            guard ref.count == 3, ref[2] == "R", let id = Int(ref[0]), id > 0,
                  let generation = Int(ref[1]), (0...65535).contains(generation) else { return nil }
            switch entries[id] {
            case .inUse(_, let current): guard current == generation else { return nil }
            case .compressed: guard generation == 0 else { return nil }
            case nil: guard generation == 0, extraObjectBodies[id] != nil else { return nil }
            }
            guard let body = objectBody(objNum: id) else { return nil }
            let scalar = tokens(body)
            return scalar.count == 1 ? Int(scalar[0]) : nil
        }

        mutating func pageObjectNumber(atIndex targetIndex: Int) -> Int? {
            guard targetIndex >= 0 else { return nil }
            if let cachedObj = pageObjByIndex[targetIndex], totalPageCount > 0 {
                return targetIndex < totalPageCount ? cachedObj : nil
            }
            guard let rootNum = rootObjNum,
                  let rootBody = objectBody(objNum: rootNum),
                  let rootDictRange = topLevelDictionaryRange(in: rootBody),
                  let rootStr = String(bytes: rootBody[rootDictRange], encoding: .isoLatin1),
                  let pagesRootNum = parseRef(forKey: "Pages", in: rootStr) else {
                return nil
            }

            var visited: Set<Int> = []
            var checkedPages: [Int: Int] = [:]
            // A malformed parent must never be used as a leaf or shift all
            // subsequent page numbers. Only cache successful lookups.
            func resolveSubtree(_ nodeNum: Int, startIndex: Int, depth: Int, checking: Bool = false) -> (matched: Int?, count: Int)? {
                guard depth <= 128, !Task.isCancelled, visited.insert(nodeNum).inserted,
                      let body = objectBody(objNum: nodeNum),
                      let dictRange = topLevelDictionaryRange(in: body),
                      let dictStr = String(bytes: body[dictRange], encoding: .isoLatin1) else { return nil }

                let type = parseNameValue(forKey: "Type", in: dictStr)
                if type == "Page" {
                    guard depth > 0, !hasTopLevelDictKey("Kids", in: dictStr) else { return nil }
                    if checking { checkedPages[startIndex] = nodeNum }
                    return (startIndex == targetIndex ? nodeNum : nil, 1)
                }
                guard type == "Pages", let raw = lastTopLevelDictValue(forKey: "Count", in: dictStr) else { return nil }
                let direct = Int(raw)
                guard let count = direct ?? indirectPageCount(raw),
                      count >= 0, count <= Int(Int32.max) - startIndex else { return nil }
                // Verify newly supported indirect counts against their descendants
                // before trusting a page offset. Keep pruning ordinary direct trees.
                let verify = checking || direct == nil
                if !verify && !(startIndex..<startIndex + count).contains(targetIndex) { return (nil, count) }
                let kids: [Int]
                if let indirect = parseRef(forKey: "Kids", in: dictStr) {
                    guard let data = objectBody(objNum: indirect),
                          let list = String(data: data, encoding: .isoLatin1),
                          let refs = parseReferenceList(list) else { return nil }
                    kids = refs
                } else {
                    guard let refs = parseRefArray(forKey: "Kids", in: dictStr) else { return nil }
                    kids = refs
                }
                var cursor = startIndex
                var matched: Int?
                for kid in kids {
                    guard let sub = resolveSubtree(kid, startIndex: cursor, depth: depth + 1, checking: verify),
                          sub.count <= startIndex + count - cursor else { return nil }
                    if let match = sub.matched {
                        if !verify { return (match, count) }
                        matched = match
                    }
                    cursor += sub.count
                }
                guard verify, cursor == startIndex + count else { return nil }
                return (matched, count)
            }
            guard let root = resolveSubtree(pagesRootNum, startIndex: 0, depth: 0),
                  let match = root.matched else { return nil }
            totalPageCount = root.count
            pageObjByIndex.merge(checkedPages) { _, new in new }
            pageObjByIndex[targetIndex] = match
            return match
        }

        func buildIncrementalAppend(
            objects: [(objNum: Int, body: Data)],
            newSize: Int,
            overrideInfoObjNum: Int? = nil
        ) -> Data? {
            guard let rootNum = rootObjNum else { return nil }
            var out = Data("\n".utf8)
            let baseOffset = data.count
            var offsets: [(objNum: Int, offset: Int)] = []

            for obj in objects {
                let objOffset = baseOffset + out.count
                let gen: Int
                if case .inUse(_, let existingGen) = entries[obj.objNum] {
                    gen = existingGen
                } else {
                    gen = 0
                }
                offsets.append((obj.objNum, objOffset))
                out.append(Data("\(obj.objNum) \(gen) obj\n".utf8))
                out.append(obj.body)
                out.append(Data("\nendobj\n".utf8))
            }

            let xrefOffset = baseOffset + out.count
            let sorted = offsets.sorted { $0.objNum < $1.objNum }
            let effectiveInfoObjNum = overrideInfoObjNum ?? infoObjNum
            func reference(_ object: Int) -> String {
                if case .inUse(_, let generation) = entries[object] { return "\(object) \(generation) R" }
                return "\(object) 0 R"
            }
            let trailerRefs = "/Root \(reference(rootNum)) /Prev \(prevStartXRef)" +
                (effectiveInfoObjNum.map { " /Info \(reference($0))" } ?? "")
            var trailerEntries = "/Size \(newSize) \(trailerRefs)"
            if let id = idEntry { trailerEntries += " /ID \(id)" }

            if usesXRefStream {
                let xrefObjNum = newSize
                let finalSize = newSize + 1
                var indexParts: [String] = []
                var binaryEntries = Data()
                var fullEntries = sorted + [(xrefObjNum, xrefOffset)]
                fullEntries.sort { $0.objNum < $1.objNum }
                for entry in fullEntries {
                    let gen: UInt16
                    if entry.objNum != xrefObjNum, case .inUse(_, let existingGen) = entries[entry.objNum] {
                        gen = UInt16(clamping: existingGen)
                    } else {
                        gen = 0
                    }
                    indexParts.append("\(entry.objNum) 1")
                    binaryEntries.append(1) // type 1
                    var offBE = UInt64(entry.offset).bigEndian
                    binaryEntries.append(Data(bytes: &offBE, count: 8))
                    var genBE = gen.bigEndian
                    binaryEntries.append(Data(bytes: &genBE, count: 2))
                }
                let dict = "<< /Type /XRef /Size \(finalSize) \(trailerRefs)\(idEntry.map { " /ID \($0)" } ?? "") /W [1 8 2] /Index [\(indexParts.joined(separator: " "))] /Length \(binaryEntries.count) >>\nstream\n"
                out.append(Data("\(xrefObjNum) 0 obj\n".utf8))
                guard let dictBytes = dict.data(using: .isoLatin1) else { return nil }
                out.append(dictBytes)
                out.append(binaryEntries)
                out.append(Data("\nendstream\nendobj\n".utf8))
                out.append(Data("startxref\n\(xrefOffset)\n%%EOF\n".utf8))
            } else {
                out.append(Data("xref\n0 1\n0000000000 65535 f \n".utf8))
                for entry in sorted {
                    let gen: Int
                    if case .inUse(_, let existingGen) = entries[entry.objNum] {
                        gen = existingGen
                    } else {
                        gen = 0
                    }
                    out.append(Data("\(entry.objNum) 1\n".utf8))
                    out.append(Data(String(format: "%010lld %05d n \n", entry.offset, gen).utf8))
                }
                let trailer = "trailer\n<< \(trailerEntries) >>\nstartxref\n\(xrefOffset)\n%%EOF\n"
                guard let trailerBytes = trailer.data(using: .isoLatin1) else { return nil }
                out.append(trailerBytes)
            }
            return out
        }
    }

    // MARK: - Page Resource & Stream Extraction Helpers

    /// Verifies that every patched page in `fileURL` has a clean single `/Contents` entry whose stream(s)
    /// decompress cleanly without double-Flate zlib magic bytes.
    static func verifyPatchedStreams(in fileURL: URL, pageIndices: Set<Int>, cacheHandle: DocumentCacheHandle? = nil) -> Bool {
        guard !pageIndices.isEmpty else { return true }
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe),
              data.count > 64 else {
            return false
        }
        var parser = PDFIncrementalFile(data: data, cacheHandle: cacheHandle)
        guard parser.parseLatestXRef(), !parser.isEncrypted else { return false }

        for pageIndex in pageIndices.sorted() {
            guard let pageRef = parser.pageObjectNumber(atIndex: pageIndex),
                  let pageObjData = parser.objectBody(objNum: pageRef),
                  let pageDictRange = topLevelDictionaryRange(in: pageObjData),
                  let dictStr = String(bytes: pageObjData[pageDictRange], encoding: .isoLatin1) else {
                return false
            }
            // Reject duplicate /Contents keys in the rewritten page dictionary
            let contentsCount = parseTopLevelDictEntries(in: dictStr).filter { $0.key == "Contents" }.count
            guard contentsCount <= 1 else { return false }

            guard let contentBytes = extractConcatenatedContents(forPageDict: dictStr, parser: &parser) else {
                return false
            }
            if hasLikelyZlibHeader(contentBytes) {
                return false
            }
        }
        return true
    }

    static func hasLikelyZlibHeader(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        let b0 = data[data.startIndex]
        let b1 = data[data.startIndex + 1]
        // RFC 1950 zlib header: CMF = 0x78 (deflate, 32K window) and (CMF*256 + FLG) % 31 == 0
        guard b0 == 0x78 else { return false }
        let validFLG = (b1 == 0x01 || b1 == 0x5E || b1 == 0x9C || b1 == 0xDA)
        guard validFLG else { return false }
        // Verify it actually inflates as valid zlib (rules out any freak coincidence)
        return decompressFlate(data) != nil
    }

    static func extractConcatenatedContents(forPageDict dictStr: String, parser: inout PDFIncrementalFile) -> Data? {
        var contentRefs: [Int] = []
        if let single = parseRef(forKey: "Contents", in: dictStr) {
            // ISO 32000-1 §7.7.3.3: /Contents may be an indirect ref to a stream OR an indirect array of stream refs
            if let body = parser.objectBody(objNum: single),
               topLevelDictionaryRange(in: body) == nil,
               let arrStr = String(data: body, encoding: .isoLatin1),
               arrStr.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
                guard let references = parseReferenceList(arrStr) else { return nil }
                contentRefs = references
            } else {
                contentRefs = [single]
            }
        } else if let multi = parseRefArray(forKey: "Contents", in: dictStr) {
            contentRefs = multi
        } else if hasTopLevelDictKey("Contents", in: dictStr) {
            // Fail closed rather than silently returning an empty stream for an unparsed /Contents entry
            return nil
        } else {
            return Data()
        }

        var combined = Data()
        for (idx, ref) in contentRefs.enumerated() {
            guard let body = parser.objectBody(objNum: ref),
                  let dRange = topLevelDictionaryRange(in: body),
                  let dStr = String(bytes: body[dRange], encoding: .isoLatin1),
                  let streamBytes = decompressStreamObject(
                    body,
                    dictStr: dStr,
                    resolvedLength: parser.resolveIntValue(forKey: "Length", in: dStr),
                    resolvedDecodeParms: parser.resolveDictValue(forKey: "DecodeParms", in: dStr),
                    resolvedFilters: parser.resolveFilterNames(in: dStr)
                  ) else {
                return nil
            }
            guard !Task.isCancelled, streamBytes.count + (idx > 0 ? 1 : 0) <= 128 * 1024 * 1024 - combined.count else { return nil }
            if idx > 0 { combined.append(Data("\n".utf8)) }
            combined.append(streamBytes)
        }
        return combined
    }

    static func extractResourcesDictionaryData(forPageDict dictStr: String, parser: inout PDFIncrementalFile) -> Data? {
        var currentDict = dictStr
        var visitedParents: Set<Int> = []
        var rawResourcesData: Data? = nil
        for _ in 0..<16 {
            if let resRef = parseRef(forKey: "Resources", in: currentDict),
               let body = parser.objectBody(objNum: resRef),
               let dRange = topLevelDictionaryRange(in: body) {
                rawResourcesData = body.subdata(in: dRange)
                break
            }
            if let inlineRes = extractDictValue(forKey: "Resources", in: currentDict) {
                rawResourcesData = inlineRes.data(using: .isoLatin1)
                break
            }
            // Inherit /Resources from ancestor /Pages node (ISO 32000-1 §7.7.3.4)
            guard let parentRef = parseRef(forKey: "Parent", in: currentDict),
                  !visitedParents.contains(parentRef),
                  let parentBody = parser.objectBody(objNum: parentRef),
                  let pRange = topLevelDictionaryRange(in: parentBody),
                  let parentDict = String(bytes: parentBody[pRange], encoding: .isoLatin1) else {
                break
            }
            visitedParents.insert(parentRef)
            currentDict = parentDict
        }
        guard let rawResourcesData else { return nil }
        // Inline indirect `/Font N 0 R` and `/ColorSpace N 0 R` once here so all consumers
        // (`pageResourceNames`, `buildSiblingFontIndex`, `uniqueAlias`, `fillColorOperator`) see them uniformly.
        let inlinedStr = resolveResourcesWithInlineSubdicts(
            resourcesData: rawResourcesData,
            includeXObject: false,
            includeFont: true,
            includeColorSpace: true,
            parser: &parser
        )
        return inlinedStr.data(using: .isoLatin1) ?? rawResourcesData
    }

    static func loadFormInfos(resourcesData: Data?, parser: inout PDFIncrementalFile) -> [String: FormXObjectInfo] {
        guard let resourcesData, let resStr = String(data: resourcesData, encoding: .isoLatin1) else { return [:] }
        var xobjDictStr: String?
        if let xoRef = parseRef(forKey: "XObject", in: resStr),
           let body = parser.objectBody(objNum: xoRef),
           let dRange = topLevelDictionaryRange(in: body) {
            xobjDictStr = String(bytes: body[dRange], encoding: .isoLatin1)
        } else {
            xobjDictStr = extractDictValue(forKey: "XObject", in: resStr)
        }
        guard let xobjDictStr else { return [:] }

        var infos: [String: FormXObjectInfo] = [:]
        for entry in parseTopLevelDictEntries(in: xobjDictStr) {
            let name = entry.key
            let parts = entry.value.split(whereSeparator: { $0.isWhitespace })
            guard parts.count == 3, parts[2] == "R", let objNum = Int(parts[0]),
                  let body = parser.objectBody(objNum: objNum),
                  let dRange = topLevelDictionaryRange(in: body),
                  let dStr = String(bytes: body[dRange], encoding: .isoLatin1),
                  parseNameValue(forKey: "Subtype", in: dStr) == "Form",
                  let nums = parseNumberArray(forKey: "BBox", in: dStr),
                  nums.count == 4 else { continue }
            let bbox = CGRect(x: nums[0], y: nums[1], width: nums[2] - nums[0], height: nums[3] - nums[1])
            var matrix = CGAffineTransform.identity
            if let mNums = parseNumberArray(forKey: "Matrix", in: dStr), mNums.count == 6 {
                matrix = CGAffineTransform(a: mNums[0], b: mNums[1], c: mNums[2], d: mNums[3], tx: mNums[4], ty: mNums[5])
            }
            infos[name] = FormXObjectInfo(objNum: objNum, bbox: bbox, matrix: matrix)
        }
        return infos
    }

    static func topLevelDictionaryRange(in data: Data) -> Range<Int>? {
        let bytes = [UInt8](data)
        guard let start = findSubsequence([60, 60], in: bytes, from: 0) else { return nil }
        var i = start + 2
        var depth = 1
        while i < bytes.count && depth > 0 {
            if bytes[i] == 40 {
                i += 1
                var sd = 1
                while i < bytes.count && sd > 0 {
                    if bytes[i] == 92 { i += 2; continue }
                    if bytes[i] == 40 { sd += 1 } else if bytes[i] == 41 { sd -= 1 }
                    i += 1
                }
                continue
            }
            if i + 1 < bytes.count && bytes[i] == 60 && bytes[i + 1] == 60 {
                depth += 1; i += 2
            } else if i + 1 < bytes.count && bytes[i] == 62 && bytes[i + 1] == 62 {
                depth -= 1; i += 2
            } else {
                i += 1
            }
        }
        guard depth == 0 else { return nil }
        return start..<i
    }

    static func findSubsequence(_ needle: [UInt8], in haystack: [UInt8], from: Int) -> Int? {
        guard needle.count > 0 && haystack.count >= needle.count else { return nil }
        let limit = haystack.count - needle.count
        var i = from
        while i <= limit {
            if haystack[i] == needle[0] {
                var match = true
                for k in 1..<needle.count where haystack[i + k] != needle[k] { match = false; break }
                if match { return i }
            }
            i += 1
        }
        return nil
    }

    static func decompressStreamObject(
        _ objBody: Data,
        dictStr: String,
        resolvedLength: Int? = nil,
        resolvedDecodeParms: String? = nil,
        resolvedFilters: [String]? = nil,
        maximumInflatedBytes: Int = 64 * 1024 * 1024
    ) -> Data? {
        let bytes = [UInt8](objBody)
        guard let end = topLevelDictionaryRange(in: objBody)?.upperBound,
              let kwPos = findSubsequence(Array("stream".utf8), in: bytes, from: end),
              kwPos + 6 < bytes.count, bytes[kwPos + 6] == 10 || bytes[kwPos + 6] == 13 else { return nil }
        var dataStart = kwPos + 6
        if dataStart < bytes.count && bytes[dataStart] == 13 { dataStart += 1 }
        if dataStart < bytes.count && bytes[dataStart] == 10 { dataStart += 1 }
        let rawSlice: Data
        let knownLength = resolvedLength ?? parseInt(forKey: "Length", in: dictStr)
        if let directLength = knownLength {
            guard directLength >= 0, directLength <= bytes.count - dataStart else { return nil }
            let end = dataStart + directLength
            var marker = end
            while marker < bytes.count && isPDFDictWhitespace(bytes[marker]) { marker += 1 }
            guard bytes[marker...].starts(with: "endstream".utf8) else { return nil }
            rawSlice = Data(bytes[dataStart..<end])
        } else {
            let endKeyword = findSubsequence(Array("endstream".utf8), in: bytes, from: dataStart) ?? bytes.count
            var dataEnd = endKeyword
            if dataEnd > dataStart && bytes[dataEnd - 1] == 10 { dataEnd -= 1 }
            if dataEnd > dataStart && bytes[dataEnd - 1] == 13 { dataEnd -= 1 }
            rawSlice = objBody.subdata(in: dataStart..<max(dataStart, dataEnd))
        }

        let hasFilterKey = hasTopLevelDictKey("Filter", in: dictStr)
        let filters = (resolvedFilters?.isEmpty == false ? resolvedFilters! : parseFilterNames(in: dictStr))
        if filters.isEmpty {
            // Fail closed: NEVER return raw compressed stream bytes when a /Filter key exists!
            guard !hasFilterKey else { return nil }
            return rawSlice
        }
        guard filters == ["FlateDecode"] || filters == ["Fl"] else {
            return nil
        }
        guard let inflated = decompressFlate(rawSlice, maximumOutput: maximumInflatedBytes) else {
            return nil
        }

        // Resolve optional /DecodeParms (supports TIFF Predictor 2 and PNG Predictors 10–15)
        let decodeParmsStr: String? = resolvedDecodeParms
            ?? extractDictValue(forKey: "DecodeParms", in: dictStr)
            ?? parseArrayValue(forKey: "DecodeParms", in: dictStr).flatMap { extractFirstDictString(in: $0) }

        if let parms = decodeParmsStr {
            func parameter(_ key: String, default value: Int) -> Int? {
                hasTopLevelDictKey(key, in: parms) ? parseInt(forKey: key, in: parms) : value
            }
            guard let predictor = parameter("Predictor", default: 1) else { return nil }
            if predictor == 1 {
                return inflated
            }
            guard let colors = parameter("Colors", default: 1),
                  let bpc = parameter("BitsPerComponent", default: 8),
                  let columns = parameter("Columns", default: 1) else { return nil }
            if predictor == 2 {
                return undoTIFFPredictor2(inflated, columns: columns, colors: colors, bitsPerComponent: bpc)
            }
            if (10...15).contains(predictor) {
                return undoPNGPredictor(inflated, columns: columns, colors: colors, bitsPerComponent: bpc)
            }
            return nil
        } else if hasTopLevelDictKey("DecodeParms", in: dictStr) {
            let rawParms = lastTopLevelDictValue(forKey: "DecodeParms", in: dictStr)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isNullArray = rawParms.hasPrefix("[") && rawParms.hasSuffix("]") &&
                rawParms.dropFirst().dropLast()
                    .split(whereSeparator: \.isWhitespace)
                    .allSatisfy { $0 == "null" }
            if rawParms == "null" || isNullArray {
                return inflated
            }
            // Indirect or array /DecodeParms that could not be resolved
            return nil
        }
        return inflated
    }

    static func parseFilterNames(in dictStr: String) -> [String] {
        guard let rawVal = lastTopLevelDictValue(forKey: "Filter", in: dictStr) else { return [] }
        let trimmed = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") {
            let ns = trimmed as NSString
            guard let rx = cachedRegex("/([A-Za-z0-9_#]+)") else { return [] }
            return rx.matches(in: trimmed, range: NSRange(location: 0, length: ns.length)).map {
                ns.substring(with: $0.range(at: 1))
            }
        }
        if trimmed.hasPrefix("/") {
            let name = String(trimmed.dropFirst())
            return name.isEmpty ? [] : [name]
        }
        return []
    }

    /// Reverses TIFF Predictor 2 horizontal differencing (ISO 32000-1 §7.4.4.4).
    static func undoTIFFPredictor2(_ data: Data, columns: Int, colors: Int, bitsPerComponent: Int) -> Data? {
        guard bitsPerComponent == 8, columns > 0, colors > 0, columns <= data.count / colors else { return nil }
        let rowBytes = columns * colors
        guard rowBytes > 0, data.count % rowBytes == 0 else { return nil }
        var out = [UInt8](data)
        let rows = out.count / rowBytes
        for r in 0..<rows {
            let base = r * rowBytes
            if rowBytes > colors {
                for i in colors..<rowBytes {
                    out[base + i] = out[base + i] &+ out[base + i - colors]
                }
            }
        }
        return Data(out)
    }

    /// Reverses PNG predictors (10–15: None, Sub, Up, Average, Paeth) per ISO 32000-1 §7.4.4.4.
    static func undoPNGPredictor(_ data: Data, columns: Int, colors: Int, bitsPerComponent: Int) -> Data? {
        guard columns > 0, colors > 0, [1, 2, 4, 8, 16].contains(bitsPerComponent),
              colors <= (Int.max - 7) / bitsPerComponent,
              columns <= (Int.max - 7) / (colors * bitsPerComponent) else { return nil }
        let rowBytes = (columns * colors * bitsPerComponent + 7) / 8
        let bpp = max(1, (colors * bitsPerComponent + 7) / 8)
        let stride = rowBytes + 1
        guard rowBytes > 0, stride > 1, data.count >= stride, data.count % stride == 0 else { return nil }
        let rows = data.count / stride
        let src = [UInt8](data)
        var out = Data()
        out.reserveCapacity(rows * rowBytes)
        var prevRow = [UInt8](repeating: 0, count: rowBytes)
        var curRow = [UInt8](repeating: 0, count: rowBytes)

        for r in 0..<rows {
            let rowStart = r * stride
            let filterType = src[rowStart]
            for i in 0..<rowBytes {
                let raw = src[rowStart + 1 + i]
                let left = i >= bpp ? curRow[i - bpp] : 0
                let up = prevRow[i]
                let upLeft = i >= bpp ? prevRow[i - bpp] : 0
                switch filterType {
                case 0: // None
                    curRow[i] = raw
                case 1: // Sub
                    curRow[i] = raw &+ left
                case 2: // Up
                    curRow[i] = raw &+ up
                case 3: // Average
                    curRow[i] = raw &+ UInt8((Int(left) + Int(up)) >> 1)
                case 4: // Paeth
                    let a = Int(left), b = Int(up), c = Int(upLeft)
                    let p = a + b - c
                    let pa = abs(p - a), pb = abs(p - b), pc = abs(p - c)
                    let pr: Int
                    if pa <= pb && pa <= pc { pr = a }
                    else if pb <= pc { pr = b }
                    else { pr = c }
                    curRow[i] = raw &+ UInt8(pr)
                default:
                    return nil
                }
            }
            out.append(contentsOf: curRow)
            prevRow = curRow
        }
        return out
    }

    // MARK: - zlib Flate Compression / Decompression (RFC 1950)

    // Refuse oversized streams before appending the next 64 KiB chunk.
    static func decompressFlate(_ input: Data, maximumOutput: Int = 64 * 1024 * 1024) -> Data? {
        guard !input.isEmpty, input.count <= Int(uInt.max), maximumOutput >= 0 else { return nil }
        var stream = z_stream()
        var status = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 65536
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let ok = input.withUnsafeBytes { inPtr -> Bool in
            guard let base = inPtr.bindMemory(to: Bytef.self).baseAddress else { return false }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)

            repeat {
                let rc = buffer.withUnsafeMutableBufferPointer { outBuf -> Int32 in
                    stream.next_out = outBuf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                status = rc
                let have = chunkSize - Int(stream.avail_out)
                guard !Task.isCancelled, have <= maximumOutput - output.count else { return false }
                if have > 0 { output.append(contentsOf: buffer[0..<have]) }
            } while status == Z_OK
            return status == Z_STREAM_END
        }
        return ok ? output : nil
    }

    static func compressFlate(_ input: Data) -> Data? {
        var bound = compressBound(uLong(input.count))
        var dst = Data(count: Int(bound))
        let rc = input.withUnsafeBytes { sPtr in
            dst.withUnsafeMutableBytes { dPtr in
                let srcBase = sPtr.bindMemory(to: Bytef.self).baseAddress
                let dstBase = dPtr.bindMemory(to: Bytef.self).baseAddress!
                return compress2(dstBase, &bound, srcBase, uLong(input.count), Z_DEFAULT_COMPRESSION)
            }
        }
        guard rc == Z_OK else { return nil }
        dst.count = Int(bound)
        return dst
    }

    // MARK: - Minimal PDF Dictionary String Helpers

    nonisolated(unsafe) static var regexCacheStorage: [String: NSRegularExpression] = [:]
    static let regexCacheLock = NSLock()

    static func cachedRegex(_ pattern: String) -> NSRegularExpression? {
        regexCacheLock.lock()
        if let existing = regexCacheStorage[pattern] {
            regexCacheLock.unlock()
            return existing
        }
        regexCacheLock.unlock()
        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
        regexCacheLock.lock()
        regexCacheStorage[pattern] = compiled
        regexCacheLock.unlock()
        return compiled
    }

    static func extractFirstDictString(in s: String) -> String? {
        guard let r = s.range(of: "<<") else { return nil }
        var idx = r.upperBound
        var depth = 1
        while idx < s.endIndex && depth > 0 {
            if s[idx] == "(" {
                idx = s.index(after: idx)
                var strDepth = 1
                while idx < s.endIndex && strDepth > 0 {
                    let ch = s[idx]
                    if ch == "\\" {
                        idx = s.index(after: idx)
                        if idx < s.endIndex { idx = s.index(after: idx) }
                        continue
                    }
                    if ch == "(" { strDepth += 1 }
                    else if ch == ")" { strDepth -= 1 }
                    idx = s.index(after: idx)
                }
            } else if s[idx...].hasPrefix("<<") {
                depth += 1; idx = s.index(idx, offsetBy: 2)
            } else if s[idx...].hasPrefix(">>") {
                depth -= 1; idx = s.index(idx, offsetBy: 2)
            } else {
                idx = s.index(after: idx)
            }
        }
        guard depth == 0 else { return nil }
        return String(s[r.lowerBound..<idx])
    }

    // MARK: - Top-Level Spec-Compliant PDF Dictionary Parser & Rewriter

    struct TopLevelDictEntry {
        let key: String
        let entryRange: Range<Int>
        let valueRange: Range<Int>
        let value: String
    }

    static func isPDFDictWhitespace(_ b: UInt8) -> Bool {
        b == 0 || b == 9 || b == 10 || b == 12 || b == 13 || b == 32
    }

    static func isPDFDictDelimiter(_ b: UInt8) -> Bool {
        b == 40 || b == 41 || b == 60 || b == 62 || b == 91 || b == 93 || b == 123 || b == 125 || b == 47 || b == 37
    }

    /// Parses all depth-1 `/Key Value` pairs inside a PDF dictionary `<< ... >>` using ISO 32000-1 byte-level
    /// tokenization. Handles zero-space compact syntax (`/Filter/FlateDecode`, `/Contents[...]`, `/Resources<<...>>`),
    /// nested dictionaries/arrays, strings, names, numbers, and indirect references without ever colliding with nested keys.
    static func parseTopLevelDictEntries(in dictStr: String) -> [TopLevelDictEntry] {
        guard let rawData = dictStr.data(using: .isoLatin1) else { return [] }
        let bytes = [UInt8](rawData)
        let n = bytes.count
        guard let openPos = findSubsequence([60, 60], in: bytes, from: 0) else { return [] }

        func skipWSAndComments(_ idx: inout Int) {
            while idx < n {
                let b = bytes[idx]
                if isPDFDictWhitespace(b) {
                    idx += 1
                } else if b == 37 { // % comment
                    idx += 1
                    while idx < n && bytes[idx] != 10 && bytes[idx] != 13 { idx += 1 }
                } else {
                    break
                }
            }
        }

        func readRegularToken(_ idx: inout Int) -> Range<Int> {
            let start = idx
            while idx < n && !isPDFDictWhitespace(bytes[idx]) && !isPDFDictDelimiter(bytes[idx]) {
                idx += 1
            }
            return start..<idx
        }

        func isAllDigits(_ range: Range<Int>) -> Bool {
            guard !range.isEmpty else { return false }
            for k in range where bytes[k] < 48 || bytes[k] > 57 { return false }
            return true
        }

        func scanValue(_ idx: inout Int) -> Range<Int>? {
            skipWSAndComments(&idx)
            guard idx < n else { return nil }
            let start = idx
            let b = bytes[idx]

            // Closing >> of parent dict -> missing value
            if b == 62 && idx + 1 < n && bytes[idx + 1] == 62 {
                return nil
            }
            // Nested dictionary << ... >>
            if b == 60 && idx + 1 < n && bytes[idx + 1] == 60 {
                idx += 2
                var depth = 1
                while idx < n && depth > 0 {
                    let c = bytes[idx]
                    if c == 40 { // literal string
                        idx += 1
                        var sd = 1
                        while idx < n && sd > 0 {
                            if bytes[idx] == 92 { idx = min(n, idx + 2); continue }
                            if bytes[idx] == 40 { sd += 1 } else if bytes[idx] == 41 { sd -= 1 }
                            idx += 1
                        }
                    } else if c == 37 {
                        while idx < n && bytes[idx] != 10 && bytes[idx] != 13 { idx += 1 }
                    } else if c == 60 && idx + 1 < n && bytes[idx + 1] == 60 {
                        depth += 1; idx += 2
                    } else if c == 62 && idx + 1 < n && bytes[idx + 1] == 62 {
                        depth -= 1; idx += 2
                    } else {
                        idx += 1
                    }
                }
                return start..<idx
            }
            // Hex string <...>
            if b == 60 {
                idx += 1
                while idx < n && bytes[idx] != 62 { idx += 1 }
                if idx < n { idx += 1 }
                return start..<idx
            }
            // Literal string (...)
            if b == 40 {
                idx += 1
                var sd = 1
                while idx < n && sd > 0 {
                    if bytes[idx] == 92 { idx = min(n, idx + 2); continue }
                    if bytes[idx] == 40 { sd += 1 } else if bytes[idx] == 41 { sd -= 1 }
                    idx += 1
                }
                return start..<idx
            }
            // Array [...]
            if b == 91 {
                idx += 1
                var depth = 1
                while idx < n && depth > 0 {
                    let c = bytes[idx]
                    if c == 40 {
                        idx += 1
                        var sd = 1
                        while idx < n && sd > 0 {
                            if bytes[idx] == 92 { idx = min(n, idx + 2); continue }
                            if bytes[idx] == 40 { sd += 1 } else if bytes[idx] == 41 { sd -= 1 }
                            idx += 1
                        }
                    } else if c == 37 {
                        while idx < n && bytes[idx] != 10 && bytes[idx] != 13 { idx += 1 }
                    } else if c == 91 {
                        depth += 1; idx += 1
                    } else if c == 93 {
                        depth -= 1; idx += 1
                    } else {
                        idx += 1
                    }
                }
                return start..<idx
            }
            // Name /...
            if b == 47 {
                idx += 1
                _ = readRegularToken(&idx)
                return start..<idx
            }
            // Number, indirect reference `N G R`, boolean, or null
            let tok1 = readRegularToken(&idx)
            guard !tok1.isEmpty else { return nil }
            if isAllDigits(tok1) {
                var probe = idx
                skipWSAndComments(&probe)
                let tok2 = readRegularToken(&probe)
                if isAllDigits(tok2) {
                    skipWSAndComments(&probe)
                    let tok3 = readRegularToken(&probe)
                    if tok3.count == 1 && bytes[tok3.lowerBound] == 82 { // 'R'
                        idx = probe
                        return start..<idx
                    }
                }
            }
            return start..<idx
        }

        var entries: [TopLevelDictEntry] = []
        var i = openPos + 2
        while i < n {
            skipWSAndComments(&i)
            guard i < n else { break }
            if bytes[i] == 62 && i + 1 < n && bytes[i + 1] == 62 {
                break
            }
            guard bytes[i] == 47 else {
                // Unexpected stray token; skip one token to stay resilient
                let previous = i
                guard scanValue(&i) != nil, i > previous else { return [] }
                continue
            }
            let keySlashStart = i
            i += 1
            let nameRange = readRegularToken(&i)
            let keyName = String(bytes: bytes[nameRange], encoding: .isoLatin1) ?? ""
            guard let valRange = scanValue(&i) else { break }
            let valStr = String(bytes: bytes[valRange], encoding: .isoLatin1) ?? ""
            entries.append(TopLevelDictEntry(
                key: keyName,
                entryRange: keySlashStart..<valRange.upperBound,
                valueRange: valRange,
                value: valStr
            ))
        }
        return entries
    }

    static func hasTopLevelDictKey(_ key: String, in dict: String) -> Bool {
        parseTopLevelDictEntries(in: dict).contains(where: { $0.key == key })
    }

    static func lastTopLevelDictEntry(forKey key: String, in dict: String) -> TopLevelDictEntry? {
        parseTopLevelDictEntries(in: dict).last(where: { $0.key == key })
    }

    static func lastTopLevelDictValue(forKey key: String, in dict: String) -> String? {
        lastTopLevelDictEntry(forKey: key, in: dict)?.value
    }

    static func parseNameValue(forKey key: String, in dict: String) -> String? {
        guard let val = lastTopLevelDictValue(forKey: key, in: dict) else { return nil }
        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        return String(trimmed.dropFirst())
    }

    static func parseNumber(forKey key: String, in dict: String) -> Double? {
        guard let val = lastTopLevelDictValue(forKey: key, in: dict) else { return nil }
        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasSuffix("R") else { return nil }
        return Double(trimmed)
    }

    static func parseNumberArray(forKey key: String, in dict: String) -> [Double]? {
        guard let arr = parseArrayValue(forKey: key, in: dict) else { return nil }
        return arr.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .split(whereSeparator: { $0.isWhitespace })
            .compactMap { Double($0) }
    }

    static func parseInt(forKey key: String, in dict: String) -> Int? {
        guard let val = lastTopLevelDictValue(forKey: key, in: dict) else { return nil }
        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasSuffix("R") else { return nil }
        return Int(trimmed)
    }

    static func parseRef(forKey key: String, in dict: String) -> Int? {
        guard let val = lastTopLevelDictValue(forKey: key, in: dict) else { return nil }
        let parts = val.split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 3, parts[2] == "R", let objNum = Int(parts[0]) else { return nil }
        return objNum
    }

    static func parseRefArray(forKey key: String, in dict: String) -> [Int]? {
        guard let arr = parseArrayValue(forKey: key, in: dict) else { return nil }
        return parseReferenceList(arr)
    }

    /// Consume the whole list. A partial match could omit real content or
    /// interpret a commented-out reference as a second drawing operation.
    private static func parseReferenceList(_ value: String) -> [Int]? {
        let bytes = Array(value.utf8)
        var cursor = 0
        func skipTrivia() {
            while cursor < bytes.count {
                if isWhitespace(bytes[cursor]) {
                    cursor += 1
                } else if bytes[cursor] == 37 {
                    while cursor < bytes.count && bytes[cursor] != 10 && bytes[cursor] != 13 { cursor += 1 }
                } else { break }
            }
        }
        func number() -> Int? {
            skipTrivia()
            let start = cursor
            var result = 0
            while cursor < bytes.count, (48...57).contains(bytes[cursor]) {
                let digit = Int(bytes[cursor] - 48)
                guard result <= (Int.max - digit) / 10 else { return nil }
                result = result * 10 + digit
                cursor += 1
            }
            guard start < cursor, cursor < bytes.count,
                  isWhitespace(bytes[cursor]) || bytes[cursor] == 37 else { return nil }
            return result
        }
        skipTrivia()
        guard cursor < bytes.count, bytes[cursor] == 91 else { return nil }
        cursor += 1
        var refs: [Int] = []
        while cursor < bytes.count {
            skipTrivia()
            guard cursor < bytes.count, !Task.isCancelled else { return nil }
            if bytes[cursor] == 93 {
                cursor += 1
                skipTrivia()
                return cursor == bytes.count ? refs : nil
            }
            guard let object = number(), object > 0, let generation = number(), generation <= 65535 else { return nil }
            skipTrivia()
            guard cursor < bytes.count, bytes[cursor] == 82 else { return nil }
            cursor += 1
            guard cursor < bytes.count, isWhitespace(bytes[cursor]) || bytes[cursor] == 37 || bytes[cursor] == 93 else { return nil }
            refs.append(object)
        }
        return nil
    }

    static func parseIntArray(forKey key: String, in dict: String) -> [Int]? {
        guard let arr = parseArrayValue(forKey: key, in: dict) else { return nil }
        let tokens = arr.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .split(whereSeparator: { $0.isWhitespace })
        let values = tokens.compactMap { Int($0) }
        return values.count == tokens.count ? values : nil
    }

    static func parseArrayValue(forKey key: String, in dict: String) -> String? {
        guard let val = lastTopLevelDictValue(forKey: key, in: dict) else { return nil }
        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("[") ? trimmed : nil
    }

    static func extractDictValue(forKey key: String, in dict: String) -> String? {
        guard let val = lastTopLevelDictValue(forKey: key, in: dict) else { return nil }
        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("<<") ? trimmed : nil
    }

    static func replaceOrInsertDictEntry(in dictStr: String, key: String, value: String) -> String {
        guard let rawData = dictStr.data(using: .isoLatin1) else { return dictStr }
        var bytes = [UInt8](rawData)
        let matches = parseTopLevelDictEntries(in: dictStr).filter { $0.key == key }
        if !matches.isEmpty {
            // Values may be whole inlined dictionaries. Preserve every input
            // byte and the original whitespace/comments around the value.
            guard let replacement = value.data(using: .isoLatin1), let first = replacement.first else { return dictStr }
            // Replace the last matching entry and drop any earlier duplicates so the output dict never has duplicate keys
            for (idx, match) in matches.enumerated().reversed() {
                if idx == matches.count - 1 {
                    let i = match.valueRange.lowerBound
                    let needsSpace = i > 0 && !isPDFDictWhitespace(bytes[i-1]) && !isPDFDictDelimiter(first)
                    bytes.replaceSubrange(match.valueRange, with: needsSpace ? Data([32]) + replacement : replacement)
                } else {
                    bytes.replaceSubrange(match.entryRange, with: [32])
                }
            }
            return String(bytes: bytes, encoding: .isoLatin1) ?? dictStr
        }
        // Otherwise insert before closing >>
        if let closeRange = dictStr.range(of: ">>", options: .backwards) {
            var copy = dictStr
            copy.insert(contentsOf: " /\(key) \(value) ", at: closeRange.lowerBound)
            return copy
        }
        return dictStr
    }

    static func removeDictEntry(in dictStr: String, key: String) -> String {
        guard let rawData = dictStr.data(using: .isoLatin1) else { return dictStr }
        let matches = parseTopLevelDictEntries(in: dictStr).filter { $0.key == key }
        guard !matches.isEmpty else { return dictStr }
        var bytes = [UInt8](rawData)
        for match in matches.reversed() {
            bytes.replaceSubrange(match.entryRange, with: [32])
        }
        return String(bytes: bytes, encoding: .isoLatin1) ?? dictStr
    }

    static func resolveResourcesWithInlineXObject(
        resourcesData: Data?,
        parser: inout PDFIncrementalFile
    ) -> String {
        resolveResourcesWithInlineSubdicts(resourcesData: resourcesData, includeXObject: true, includeFont: false, parser: &parser)
    }

    static func resolveResourcesWithInlineSubdicts(
        resourcesData: Data?,
        includeXObject: Bool,
        includeFont: Bool,
        includeColorSpace: Bool = false,
        parser: inout PDFIncrementalFile
    ) -> String {
        var result = resourcesData.flatMap { String(data: $0, encoding: .isoLatin1) } ?? "<< >>"
        if includeXObject,
           let xoRef = parseRef(forKey: "XObject", in: result),
           let body = parser.objectBody(objNum: xoRef),
           let dRange = topLevelDictionaryRange(in: body),
           let inlineXO = String(bytes: body[dRange], encoding: .isoLatin1) {
            result = replaceOrInsertDictEntry(in: result, key: "XObject", value: inlineXO)
        }
        if includeFont,
           let fRef = parseRef(forKey: "Font", in: result),
           let body = parser.objectBody(objNum: fRef),
           let dRange = topLevelDictionaryRange(in: body),
           let inlineF = String(bytes: body[dRange], encoding: .isoLatin1) {
            result = replaceOrInsertDictEntry(in: result, key: "Font", value: inlineF)
        }
        if includeColorSpace,
           let csRef = parseRef(forKey: "ColorSpace", in: result),
           let body = parser.objectBody(objNum: csRef),
           let dRange = topLevelDictionaryRange(in: body),
           let inlineCS = String(bytes: body[dRange], encoding: .isoLatin1) {
            result = replaceOrInsertDictEntry(in: result, key: "ColorSpace", value: inlineCS)
        }
        return result
    }

    static func mergeSubdictEntries(key: String, intoResourcesStr baseStr: String, entries: [(name: String, objNum: Int)]) -> String {
        let addedText = entries.map { "/\($0.name) \($0.objNum) 0 R" }.joined(separator: " ")

        if let subEntry = lastTopLevelDictEntry(forKey: key, in: baseStr),
           subEntry.value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<<"),
           var bytes = baseStr.data(using: .isoLatin1).map({ [UInt8]($0) }) {
            var updatedSub = subEntry.value
            if let subClose = updatedSub.range(of: ">>", options: .backwards) {
                updatedSub.insert(contentsOf: " \(addedText) ", at: subClose.lowerBound)
                if let subBytes = updatedSub.data(using: .isoLatin1) {
                    bytes.replaceSubrange(subEntry.valueRange, with: subBytes)
                    if let merged = String(bytes: bytes, encoding: .isoLatin1) {
                        return merged
                    }
                }
            }
        }
        return replaceOrInsertDictEntry(in: baseStr, key: key, value: "<< \(addedText) >>")
    }

}
