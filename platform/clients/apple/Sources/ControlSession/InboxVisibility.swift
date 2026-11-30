import AtlasControlKit
import Foundation

/// One continuous presentation of a subject. A reply belongs only to the request that
/// started that presentation; neither a late reply nor a cancelled timer can mark another.
@MainActor
final class InboxVisibility {
    struct Subject: Equatable {
        let kind: String
        let key: String
    }

    static func subject(for page: PageMessage?) -> Subject? {
        guard let page, let path = page.path, (page.blocks ?? []).contains(where: { block in
            switch block.content {
            case .header, .item: true
            default: false
            }
        }) else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 4, components[0].isEmpty, components[1] == "k",
              let kind = String(components[2]).removingPercentEncoding, !kind.isEmpty, kind != "_",
              let key = String(components[3]).removingPercentEncoding, !key.isEmpty else { return nil }
        return Subject(kind: kind, key: key)
    }

    private let clock: any SessionClock
    private let request: @MainActor (String) -> Void
    private let mark: @MainActor (Subject, [String]) -> Void
    private var subject: Subject?
    private var requestID: String?
    private var timer: (any ScheduledAction)?
    private var occurrences: [String]?

    init(clock: any SessionClock, request: @escaping @MainActor (String) -> Void,
         mark: @escaping @MainActor (Subject, [String]) -> Void) {
        self.clock = clock
        self.request = request
        self.mark = mark
    }

    func show(_ next: Subject?) {
        guard next != subject else { return }
        timer?.cancel()
        timer = nil
        subject = next
        requestID = nil
        occurrences = nil
        guard next != nil else { return }
        let id = UUID().uuidString
        requestID = id
        request(id)
    }

    func invalidate(unless current: Subject?) {
        if subject != current { show(nil) }
    }

    func receive(_ id: String, entries: [InboxEntryModel]?) {
        guard requestID == id, let subject else { return }
        let ids = entries.map { entries in
            entries.compactMap { entry -> String? in
                guard entry.subjectKind == subject.kind, entry.subjectKey == subject.key,
                      entry.read == false, let key = entry.key, !key.isEmpty else { return nil }
                return key
            }
        }
        receive(id, occurrences: ids)
    }

    func receive(_ id: String, occurrences: [String]?) {
        guard requestID == id, timer == nil else { return }
        guard let occurrences else {
            show(nil)
            return
        }
        self.occurrences = occurrences
        timer = clock.schedule(after: 2) { [weak self] in
            guard let self, self.requestID == id else { return }
            self.finishIfReady()
        }
    }
    private func finishIfReady() {
        guard let subject, let occurrences else { return }
        requestID = nil
        self.occurrences = nil
        timer = nil
        if !occurrences.isEmpty { mark(subject, occurrences) }
    }
}
