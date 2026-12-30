//
//  ViewerModels.swift
//  ExtractInteract
//
//  The state of one document viewer (`NativePDFDocumentViewer`), split by what it is about.
//
//  SwiftUI tracks an observable object property by property: a view is drawn again only when a
//  property it read while drawing changes. So the grouping below is for ownership; what keeps a toast
//  from redrawing the PDF view is that the toast is drawn by a part of the window that reads nothing else.
//  Values that are never drawn (tasks, ledgers, monitors) are `@ObservationIgnored`.
//

import SwiftUI
import PDFKit

/// The open file, the page being read, and saving.
@Observable
final class ViewerDocumentModel {
    /// The file this viewer reads from and saves to.
    var activeDocumentURL: URL
    var pdfDocument: PDFDocument?
    /// The view showing `pdfDocument`; set once it exists (weak to avoid retain cycles with closures).
    @ObservationIgnored weak var primaryPDFView: PDFView?
    /// Private copy of the document for background work, so nothing off the main thread touches `pdfDocument`.
    var backgroundDocument: PDFBackgroundDocument? = nil
    /// Why the document could not be shown; replaces the loading spinner.
    var loadErrorMessage: String? = nil
    /// Set when the document on screen is a PDF converted from this presentation or text document.
    var importSourceURL: URL?

    // Pages
    var currentPageIndex: Int = 0
    var totalPages: Int = 1
    /// What is typed in the page field; follows `currentPageIndex` while the field is not being edited.
    var pageInputText: String = "1"
    var bookmarkedPages: Set<Int> = []
    var detectedHandout: HandoutDetectionResult? = nil
    @ObservationIgnored var handoutDetectionTask: Task<Void, Never>? = nil
    @ObservationIgnored var searchPrewarmTask: Task<Void, Never>? = nil
    @ObservationIgnored var initialAnnotationScanTask: Task<Void, Never>? = nil

    // Saving
    var hasUnsavedAnnotations: Bool = false
    /// Tracks whether annotations/page-edits (not just outline tree edits) need flushing before external disk operations.
    @ObservationIgnored var hasPendingAnnotationEdits: Bool = false
    /// Specific pages whose annotations or rotations changed since the last save.
    @ObservationIgnored var dirtyAnnotationPages: Set<Int> = []
    @ObservationIgnored var dirtyRotationPages: Set<Int> = []
    @ObservationIgnored var hasPendingOutlineEdits: Bool = false
    /// Non-blocking status shown in the window subtitle during manual saves or Save Copy.
    var savingStatusText: String? = nil
    /// Why the last save failed; nil once a save succeeds. Shown in the window subtitle.
    var saveErrorMessage: String? = nil
    /// True once this session has edited a converted copy that has not been saved to a real location.
    var convertedCopyHasSessionEdits: Bool = false
    @ObservationIgnored var autoSaveTask: Task<Void, Never>? = nil
    @ObservationIgnored var saveLedger = ViewerSaveLedger()
    /// When the file's contents were last kept as an earlier version (see `PDFDocumentSaver`).
    @ObservationIgnored var lastVersionPreservedAt: Date? = nil
    /// Identifies this viewer to the window manager so pending edits are saved on quit and on close.
    @ObservationIgnored let sessionID = UUID()

    init(url: URL, importedFrom: URL?) {
        self.activeDocumentURL = url
        self.importSourceURL = importedFrom
    }
}

/// Short-lived feedback: toasts, export progress, the figure shelf and Quick Look.
@Observable
final class ViewerFeedbackModel {
    var toastMessage: String?

    // Batch export
    var isExporting: Bool = false
    var exportProgress: Double = 0.0
    var exportStatus: String = ""
    @ObservationIgnored var currentExportTask: Task<Void, Never>? = nil

    var isDropTargeted: Bool = false
    /// Figures collected from different pages, shown in a strip along the bottom of the window.
    var shelfItems: [FigureShelfItem] = []
    /// The file Quick Look is showing, if any.
    var quickLookURL: URL? = nil
}

/// Find in document: the query, the matches and which one is shown.
@Observable
final class ViewerSearchModel {
    var isSearchVisible: Bool = false
    var searchQuery: String = ""
    var isFuzzySearch: Bool = false
    var searchResults: [PDFSearchMatch] = []
    var matchesPerPage: [Int: Int] = [:]
    var searchGeneration: Int = 0
    var currentSearchIndex: Int = 0
    var isSearching: Bool = false
    var prewarmPercent: Int?
    var indexingPercent: Int?
    var searchStatus: String {
        if let percent = indexingPercent ?? prewarmPercent { return "Indexing \(percent)%" }
        return "Searching…"
    }
    var activeSearchSelection: PDFSelection? = nil
    var activeSearchHotspotId: UUID? = nil
    var searchMatchedHotspotIds: Set<UUID> = []
    var searchSelections: [PDFSelection] = []
    @ObservationIgnored var searchTask: Task<Void, Never>? = nil
}

/// The active tool, markup and text-formatting settings, and the figure and text boxes found on each page.
@Observable
final class ViewerToolsModel {
    // Inspection tools and page layout
    var isLoupeActive: Bool = false
    var isSnipModeActive: Bool = false
    var isImageHotspotsVisible: Bool = true
    var isTextHotspotsVisible: Bool = false
    var isContinuousScroll: Bool = false
    var isSmartFitActive: Bool = true

    // Markup
    var isHighlighterActive: Bool = false
    var activeHighlightColor: StudentHighlightColor = .yellow
    var activeMarkupStyle: StudentMarkupStyle = .highlight
    var isAddNoteModeActive: Bool = false
    var isAddTextBoxModeActive: Bool = false
    var isImageEditModeActive: Bool = false
    var isMultiSelectModeActive: Bool = false
    /// True whenever `InlinePDFTextView` is open for direct text typing on a slide.
    var isInlineTextEditing: Bool = false
    /// The sticky note whose editor card is open.
    var activePopoverRecord: StudentAnnotationRecord? = nil

    // Markup bar and text formatting
    var isMarkupBarVisible: Bool = false
    var activeTextColor: Color = .black
    var activeFontSize: CGFloat = 14.0
    var activeIsBold: Bool = false
    var activeIsItalic: Bool = false
    var activeAlignment: NSTextAlignment = .left
    var activeHasBackground: Bool = false
    var selectedTextAnnotationRecord: StudentAnnotationRecord? = nil

    /// Shift is held in this viewer's window; switches OCR and export buttons to their enhanced variants.
    var isShiftHeld: Bool = false

    // Figure and text boxes
    /// Boxes found so far, by page.
    var pageHotspots: [Int: [Hotspot]] = [:] {
        didSet { pageHotspotsRevision &+= 1 }
    }
    /// Counts changes to `pageHotspots`, so the PDF view can tell new boxes from old without comparing them.
    @ObservationIgnored private(set) var pageHotspotsRevision = 0
    var ocredPages: Set<Int> = []
    /// Which pages have been scanned.
    @ObservationIgnored var scanLedger = HotspotScanLedger()
    /// The scan of the current page and its neighbours; cancelled whenever the page changes.
    @ObservationIgnored var imagePreScanTask: Task<Void, Never>? = nil
    @ObservationIgnored var textPreScanTask: Task<Void, Never>? = nil
    @ObservationIgnored var figureImagePrewarmTask: Task<Void, Never>? = nil

    // Event monitors for this viewer's window
    @ObservationIgnored var flagsMonitor: Any? = nil
    @ObservationIgnored var keyMonitor: Any? = nil
}

/// The sidebar: which list it shows, the Table of Contents being edited, and the Notes list.
@Observable
final class ViewerSidebarModel {
    // A narrow layout can temporarily hide the sidebar. Only explicit choices
    // change the per-document preference, including a request to show it again.
    private(set) var prefersSidebar = true
    private var automaticallyCollapsed = false
    var isSidebarVisible: Bool {
        get { prefersSidebar && !automaticallyCollapsed }
        set {
            automaticallyCollapsed = false
            prefersSidebar = newValue
        }
    }

    func updateCompactLayout(_ compact: Bool) {
        automaticallyCollapsed = compact
    }

    func restoreSidebarPreference(_ visible: Bool) {
        prefersSidebar = visible
    }

    var sidebarMode: ViewerSidebarMode = .thumbnails
    /// The list to go back to when search results are cleared.
    var previousSidebarMode: ViewerSidebarMode = .thumbnails
    var isThumbnailFilterActive: Bool = false
    var isTOCFilterActive: Bool = false

    // Table of Contents
    var outlineNodes: [TOCItemNode] = []
    var showBulkPasteSheet: Bool = false
    var renameTargetNodeId: UUID? = nil
    var renameTargetTitle: String = ""
    var showRenameAlert: Bool = false
    var addSubheadingTargetNodeId: UUID? = nil
    var newSubheadingTitle: String = ""
    var showAddSubheadingAlert: Bool = false

    // Notes & Highlights
    /// The Notes list: every page's entries in page order.
    var documentAnnotations: [StudentAnnotationRecord] = []
    @ObservationIgnored var reloadAnnotationsTask: Task<Void, Never>? = nil
    /// The Notes entries of each page that has any, so a change to one page rebuilds only that page.
    @ObservationIgnored var notesByPage: [Int: [StudentAnnotationRecord]] = [:]
    /// Pages holding a text box, for changes that do not identify the affected page.
    @ObservationIgnored var pagesWithTextBoxes: Set<Int> = []
    /// Pages waiting for the next refresh; nil means every page.
    @ObservationIgnored var pendingNotePages: Set<Int>? = []
    @ObservationIgnored var notesRefreshScheduled = false
}
