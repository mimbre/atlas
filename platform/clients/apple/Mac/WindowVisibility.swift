#if os(macOS)
import AppKit
import SwiftUI

/// Reports whether the window actually exposes its content, including app hide and minimise.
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
        view.changed?(false)
        NotificationCenter.default.removeObserver(view)
    }

    final class Observer: NSView {
        var changed: ((Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            let center = NotificationCenter.default
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification] {
                center.addObserver(self, selector: #selector(report), name: name, object: window)
            }
            for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                center.addObserver(self, selector: #selector(report), name: name, object: nil)
            }
            report()
        }

        @objc func report() {
            changed?(window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) && !NSApp.isHidden } ?? false)
        }
    }
}
#endif
