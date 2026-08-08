import AppKit
import WebKit
import WPSKit

/// The Report pane (`55 §5.2`): a shell-owned **`.split`** pane drawn under the
/// Details listing of an Analysis, showing the model's report.
///
/// It renders `WPAnalysisRunner.reportState(for:)` and nothing else — a pure
/// state machine pinned by tests, with this file as the AppKit surface. It never
/// starts work: opening the *pane* is not a command, opening the *analysis* is.
///
/// The web view is locked down exactly as IMAP's reading pane is (`20 §11`):
/// JavaScript off, no base URL, and a navigation delegate that permits the
/// initial load and refuses everything else. The document it loads has already
/// been through `AnalysisHTMLSanitizer`, which is the real protection.
@MainActor
final class AnalysisReportPaneController: NSObject, ContainerPaneController {
    let view: NSView

    private let analysisURI: ObjectURI
    private weak var runner: WPAnalysisRunner?
    private var observerToken: UUID?

    private let caption = NSTextField(labelWithString: "")
    private let placeholder = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let webView: WKWebView
    /// What the web view is currently showing, so a repeated state change does
    /// not reload the document and throw away the reader's scroll position.
    private var loadedHTML: String?
    private var hasLoadedOnce = false

    init(analysis: WPAnalysis, runner: WPAnalysisRunner?) {
        analysisURI = analysis.uri
        self.runner = runner

        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        webView = WKWebView(frame: .zero, configuration: configuration)

        let container = NSView()
        view = container
        super.init()

        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isHidden = true

        caption.font = .systemFont(ofSize: 10)
        caption.textColor = .secondaryLabelColor
        caption.lineBreakMode = .byTruncatingTail
        caption.translatesAutoresizingMaskIntoConstraints = false
        caption.isHidden = true

        placeholder.font = .systemFont(ofSize: 12)
        placeholder.textColor = .secondaryLabelColor
        placeholder.alignment = .center
        placeholder.lineBreakMode = .byWordWrapping
        placeholder.maximumNumberOfLines = 0
        placeholder.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.isHidden = true

        container.addSubview(caption)
        container.addSubview(webView)
        container.addSubview(placeholder)
        container.addSubview(spinner)
        NSLayoutConstraint.activate([
            caption.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            caption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            caption.trailingAnchor.constraint(
                lessThanOrEqualTo: container.trailingAnchor, constant: -10),
            webView.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 3),
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            placeholder.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            placeholder.leadingAnchor.constraint(
                equalTo: container.leadingAnchor, constant: 24),
            placeholder.trailingAnchor.constraint(
                equalTo: container.trailingAnchor, constant: -24),
            spinner.bottomAnchor.constraint(
                equalTo: placeholder.topAnchor, constant: -10),
            spinner.centerXAnchor.constraint(equalTo: container.centerXAnchor),
        ])

        observerToken = runner?.addReportObserver(for: analysisURI) { [weak self] in
            self?.render()
        }
        render()
    }

    deinit {
        // `deinit` is nonisolated; the runner and the token are both simple
        // values, so the deregistration hops to the main actor with copies
        // rather than capturing `self`.
        if let token = observerToken, let runner {
            let uri = analysisURI
            Task { @MainActor in runner.removeReportObserver(for: uri, token: token) }
        }
    }

    // MARK: - ContainerPaneController

    /// **Deliberately a no-op.** The report is about the kept set as a whole, not
    /// about whichever row is selected — and the pane contract explicitly allows
    /// a split pane to ignore selection (`55 §5.2`).
    func show(_ object: WPObject?) {}

    /// The shell calls this after every container reload, which is exactly when
    /// a filter run has just landed — so it doubles as a second, free refresh
    /// signal beside the runner's own observer (`55 §8.4`).
    func setObjects(_ objects: [WPObject]) { render() }

    var selectedObjects: [WPObject] { [] }
    func selectURIs(_ uris: Set<ObjectURI>) {}

    /// **False on purpose:** the container activity bar carries the filter's and
    /// the report's progress, and suppressing it would silence both.
    var showsOwnActivityStatus: Bool { false }

    var supportsZoom: Bool { false }
    var zoomLevel: Int { 0 }
    func setZoomLevel(_ level: Int) {}
    func zoomIn() {}
    func zoomOut() {}

    // MARK: - Rendering

    private func render() {
        guard let runner else { return showPlaceholder(AnalysisReportMessages.noTask) }
        switch runner.reportState(for: analysisURI) {
        case .noTask:
            showPlaceholder(AnalysisReportMessages.noTask)
        case .filtering:
            showPlaceholder(AnalysisReportMessages.filtering, busy: true)
        case .empty:
            showPlaceholder(AnalysisReportMessages.empty)
        case .unavailable(let reason):
            showPlaceholder(reason)
        case .generating(let phase):
            showPlaceholder(phase, busy: true)
        case .failed(let reason):
            showPlaceholder(AnalysisReportMessages.failedPane(reason))
        case .ready(let html, let captionText):
            showDocument(html, caption: captionText)
        }
    }

    private func showPlaceholder(_ text: String, busy: Bool = false) {
        placeholder.stringValue = text
        placeholder.isHidden = false
        caption.isHidden = true
        webView.isHidden = true
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

    private func showDocument(_ html: String, caption captionText: String) {
        placeholder.isHidden = true
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        caption.stringValue = captionText
        caption.isHidden = captionText.isEmpty
        webView.isHidden = false
        // Reloading an unchanged document would throw away the reader's scroll
        // position every time the container reloads.
        guard loadedHTML != html else { return }
        loadedHTML = html
        hasLoadedOnce = false
        webView.loadHTMLString(html, baseURL: nil)
    }
}

// MARK: - Navigation: the initial load only, nothing else

extension AnalysisReportPaneController: WKNavigationDelegate {
    /// The sanitizer already removed every link, so nothing *should* navigate.
    /// This refuses anyway — a report is a document to read, and the one thing
    /// a locked-down view must never do is follow something the sanitizer
    /// missed. Unlike IMAP's pane it does not hand links to the browser,
    /// because links are not allowed here at all (owner decision 2).
    nonisolated func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        Task { @MainActor in
            if self.hasLoadedOnce {
                decisionHandler(.cancel)
            } else {
                self.hasLoadedOnce = true
                decisionHandler(.allow)
            }
        }
    }
}
