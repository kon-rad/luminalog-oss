import SwiftUI
import WebKit

/// A bundled-only renderer. Native code owns account scope and evidence; the
/// WebView receives labels and identifiers only, never excerpts or source text.
struct KnowledgeGraphWebView: UIViewRepresentable {
    let snapshot: KnowledgeGraphSnapshot
    let reduceMotion: Bool
    let resetToken: Int
    let onEntity: (String) -> Void
    let onEdge: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(context.coordinator, name: "graphSelect")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.scrollView.bounces = false
        view.allowsBackForwardNavigationGestures = false
        // Any touch inside the viewer belongs to the graph: suspend the
        // navigation swipe-back gesture until the touch ends.
        let touch = UILongPressGestureRecognizer(target: context.coordinator,
                                                 action: #selector(Coordinator.touchChanged(_:)))
        touch.minimumPressDuration = 0
        touch.cancelsTouchesInView = false
        touch.delegate = context.coordinator
        view.addGestureRecognizer(touch)
        if let url = Bundle.main.url(forResource: "knowledge-graph", withExtension: "html") {
            context.coordinator.allowedURL = url.standardizedFileURL
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onEntity = onEntity
        coordinator.onEdge = onEdge
        coordinator.pending = snapshot
        coordinator.reduceMotion = reduceMotion
        if coordinator.resetToken != resetToken {
            coordinator.resetToken = resetToken
            if coordinator.isLoaded {
                view.callAsyncJavaScript("window.resetKnowledgeGraph()", arguments: [:],
                                         in: nil, in: .page, completionHandler: nil)
            }
        }
        coordinator.render(in: view)
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.setSwipeBack(enabled: true, from: view)
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "graphSelect")
        view.navigationDelegate = nil
        // Destroy the page and its in-memory labels when the Swift view closes.
        view.loadHTMLString("", baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler, UIGestureRecognizerDelegate {
        var allowedURL: URL?
        var pending: KnowledgeGraphSnapshot?
        var reduceMotion = false
        var resetToken = 0
        var onEntity: ((String) -> Void)?
        var onEdge: ((String) -> Void)?
        private var loaded = false
        var isLoaded: Bool { loaded }
        private var rendered: KnowledgeGraphSnapshot?
        private var renderedReduceMotion = false

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc func touchChanged(_ g: UILongPressGestureRecognizer) {
            guard let view = g.view else { return }
            switch g.state {
            case .began: setSwipeBack(enabled: false, from: view)
            case .ended, .cancelled, .failed: setSwipeBack(enabled: true, from: view)
            default: break
            }
        }

        func setSwipeBack(enabled: Bool, from view: UIView) {
            var responder: UIResponder? = view
            while let next = responder?.next {
                if let controller = next as? UIViewController {
                    controller.navigationController?.interactivePopGestureRecognizer?.isEnabled = enabled
                    return
                }
                responder = next
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url, url.isFileURL,
                  url.standardizedFileURL == allowedURL else {
                decisionHandler(.cancel); return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded = true
            render(in: webView)
        }

        func render(in webView: WKWebView) {
            guard loaded, let snapshot = pending,
                  snapshot != rendered || reduceMotion != renderedReduceMotion else { return }
            let visible = Set(snapshot.entities.map(\.id))
            let payload: [String: Any] = [
                "nodes": snapshot.entities.map { ["id": $0.id, "title": $0.label, "kind": $0.kind] },
                "links": snapshot.edges.filter { visible.contains($0.source) && visible.contains($0.target) }
                    .map { ["id": $0.id, "source": $0.source, "target": $0.target, "predicate": $0.predicate] },
                "reduceMotion": reduceMotion
            ]
            rendered = snapshot
            renderedReduceMotion = reduceMotion
            webView.callAsyncJavaScript("window.renderKnowledgeGraph(data)", arguments: ["data": payload],
                                        in: nil, in: .page, completionHandler: nil)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "graphSelect", let data = message.body as? [String: String],
                  let kind = data["kind"], let id = data["id"], let snapshot = rendered else { return }
            if kind == "entity", snapshot.entities.contains(where: { $0.id == id }) { onEntity?(id) }
            if kind == "edge", snapshot.edges.contains(where: { $0.id == id }) { onEdge?(id) }
        }
    }
}
