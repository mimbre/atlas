#if os(macOS)
import AppKit
import SwiftUI

/// Reports whether the subject column's window is active and visible.
struct WindowVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        view.changed = changed
        return view
    }

    func updateNSView(_ view: Observer, context: Context) {
        view.changed = changed
    }

    static func dismantleNSView(_ view: Observer, coordinator: ()) {
        view.stop()
    }

    final class Observer: NSView {
        var changed: ((Bool) -> Void)?
        private var last: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let window else { return }
            let center = NotificationCenter.default
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didResignKeyNotification] {
                center.addObserver(self, selector: #selector(report), name: name, object: window)
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                         NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                center.addObserver(self, selector: #selector(report), name: name, object: nil)
            }
            report()
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            if last != false { changed?(false) }
            last = false
        }

        @objc func report() {
            let visible = isSubjectVisible()
            if visible != last {
                last = visible
                changed?(visible)
            }
        }

        private func isSubjectVisible() -> Bool {
            guard let window else { return false }
            return window.isVisible && window.isKeyWindow && !window.isMiniaturized &&
                window.occlusionState.contains(.visible) && NSApp.isActive && !NSApp.isHidden
        }
    }
}
#endif
