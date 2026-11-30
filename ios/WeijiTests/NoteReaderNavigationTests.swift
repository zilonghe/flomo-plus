import SwiftUI
import UIKit
import XCTest
@testable import Weiji

@MainActor
final class NoteReaderNavigationTests: XCTestCase {
    private static let date = "2026-11-29T12:00:00Z"
    private static func note(_ id: String) -> Note {
        Note(id: id, body: "Reader body \(id)", createdAt: date, revision: 1)
    }

    func testLeadingControlsZeroHopMultiHopEditingAndRemotePrune() {
        let a = Self.note("A"), b = Self.note("B"), c = Self.note("C")
        let notes = [a.id: a, b.id: b, c.id: c]
        var stack = NoteReaderStack()
        func check(_ back: Bool, _ close: Bool, editing: Bool = false, in live: [String: Note],
                   file: StaticString = #filePath, line: UInt = #line) {
            let controls = NoteReaderView.leadingControls(isEditing: editing, hasLiveBack: stack.hasLiveEntry(in: live))
            XCTAssertEqual(controls.showBack, back, file: file, line: line)
            XCTAssertEqual(controls.showClose, close, file: file, line: line)
        }

        check(false, true, in: notes)
        stack.push(a.id) // 换一条
        check(true, true, in: notes)
        stack.push(b.id) // 相关笔记
        check(true, true, in: notes)
        check(false, false, editing: true, in: notes)
        XCTAssertEqual(stack.popLive(in: notes)?.id, b.id)
        check(true, true, in: notes)
        XCTAssertEqual(stack.popLive(in: notes)?.id, a.id)
        check(false, true, in: notes)
        check(false, false, editing: true, in: notes)

        stack.push(a.id)
        stack.push(b.id)
        let remaining = [c.id: c]
        check(false, true, in: remaining)
        stack.prune(using: remaining)
        XCTAssertTrue(stack.ids.isEmpty)
        XCTAssertNil(stack.popLive(in: remaining))
        check(false, true, in: remaining)
    }

    func testMultiHopReaderBackStepsOneByOneAndCloseDismissesImmediately() async throws {
        try await withReader(style: .light, type: .large) { store, window, host in
            let reader = try await presentedReader(from: host)
            try await self.assertBackToC(store: store, view: reader.view)
            let feedback = try await self.element(label: "减少此类相关笔记", in: reader.view)
            // Keep the real visit ID so the store can still be queried after its UI is gone.
            let visit = try XCTUnwrap(Mirror(reflecting: store.walk).descendant("_readerVisit") as? UUID)
            XCTAssertTrue(feedback.accessibilityActivate())
            let notice = try await self.eventually("C's feedback notice") { store.walk.feedbackNotice(for: visit) }
            XCTAssertEqual(notice.focusNoteId, "C")
            XCTAssertEqual(notice.undoId, "feedback-E")
            try await self.assertClose(store: store, window: window, host: host)
            XCTAssertNil(store.walk.feedbackNotice(for: visit))
        }
    }

    func testMultiHopToolbarGeometryAcrossLightDarkAndAXL() async throws {
        for (style, type) in [
            (UIUserInterfaceStyle.light, UIContentSizeCategory.large),
            (.dark, .large),
            (.light, .accessibilityExtraLarge),
        ] {
            try await withReader(style: style, type: type) { store, window, host in
                let reader = try await self.presentedReader(from: host)
                let controls = try await [
                    self.element(id: "detail-back-button", in: reader.view),
                    self.element(id: "detail-close-button", in: reader.view),
                    self.element(label: "换一条", in: reader.view),
                    self.element(id: "detail-edit-button", in: reader.view),
                    self.element(label: "更多操作", in: reader.view),
                ]
                XCTAssertEqual(reader.view.traitCollection.userInterfaceStyle, style)
                XCTAssertEqual(reader.view.traitCollection.preferredContentSizeCategory, type)
                XCTAssertEqual(window.bounds.size, CGSize(width: 390, height: 844))
                let safeArea = reader.view.convert(reader.view.safeAreaLayoutGuide.layoutFrame, to: window)
                let frames = controls.map { window.convert($0.accessibilityFrame, from: window.screen.coordinateSpace) }
                for (index, frame) in frames.enumerated() {
                    let context = "\(style.rawValue) \(type.rawValue) \(controls[index].accessibilityLabel ?? ""): \(frame)"
                    XCTAssertGreaterThanOrEqual(frame.width, 44, context)
                    XCTAssertGreaterThanOrEqual(frame.height, 44, context)
                    XCTAssertGreaterThanOrEqual(frame.minX, 0, context)
                    XCTAssertLessThanOrEqual(frame.maxX, 390, context)
                    XCTAssertGreaterThanOrEqual(frame.minY, safeArea.minY, context)
                    XCTAssertLessThanOrEqual(frame.maxY, safeArea.maxY, context)
                    for other in frames.dropFirst(index + 1) {
                        XCTAssertFalse(frame.intersects(other), "\(context) overlaps \(other)")
                    }
                }
                try await self.assertBackToC(store: store, view: reader.view)
                try await self.assertClose(store: store, window: window, host: host)
            }
        }
    }

    private struct Source: View {
        @Bindable var store: AppStore
        let stack: NoteReaderStack

        var body: some View {
            Text("来源笔记列表")
                .accessibilityIdentifier("reader-test-source")
                .fullScreenCover(item: $store.detail) { detail in
                    NavigationStack {
                        NoteReaderView(store: store, note: detail.note, source: detail.source, initialBackStack: stack)
                    }
                }
        }
    }

    private func withReader(style: UIUserInterfaceStyle, type: UIContentSizeCategory,
                            body: (AppStore, UIWindow, UIViewController) async throws -> Void) async throws {
        let notes = ["A", "B", "C", "D", "E"].map(Self.note)
        let byID = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0) })
        let wireNotes = try Dictionary(uniqueKeysWithValues: notes.map { note in
            let data = try JSONEncoder().encode(note)
            return (note.id, String(decoding: data, as: UTF8.self))
        })
        let snapshot = notes.compactMap { wireNotes[$0.id] }.joined(separator: ",")
        let c = try XCTUnwrap(wireNotes["C"]), d = try XCTUnwrap(wireNotes["D"]), e = try XCTUnwrap(wireNotes["E"])
        let date = Self.date
        let (config, transport) = try StubProtocol.make { request in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/session"):
                return .init(status: 200, body: #"{"user":{"id":"nav-test","name":"Navigation"},"codexAvailable":false,"walkFeedback":[]}"#)
            case ("GET", "/api/notes"):
                return .init(status: 200, body: #"{"notes":[\#(snapshot)],"deleted":[]}"#)
            case ("GET", "/api/notes/D/related"):
                return .init(status: 200, body: #"{"focus":\#(d),"mode":"lexical","indexed":0,"total":5,"related":[]}"#)
            case ("GET", "/api/notes/C/related"):
                return .init(status: 200, body: #"{"focus":\#(c),"mode":"lexical","indexed":0,"total":5,"related":[{"id":"E","score":0.5,"relevancePercent":50,"sharedTags":[],"note":\#(e)}]}"#)
            case ("POST", "/api/walk/feedback"):
                return .init(status: 200, body: #"{"created":true,"item":{"id":"feedback-E","kind":"note","target":"E","label":"E","focusNoteId":"C","createdAt":"\#(date)"}}"#)
            default:
                XCTFail("Unexpected request: \(String(describing: request.url))")
                return .init(status: 404, body: "{}")
            }
        }
        defer { transport.invalidateAndCancel(); StubProtocol.remove(config) }
        let store = AppStore(initial: config, temporary: true, reset: true, makeTransport: StubProtocol.transport)
        store.start()
        _ = try await eventually("notes and feedback ready") {
            store.notesById.count == notes.count && store.walk.feedbackLoaded && !store.syncing ? true : nil
        }

        var stack = NoteReaderStack()
        ["A", "B", "C"].forEach { stack.push($0) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first {
            $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive
        })
        let previousKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.overrideUserInterfaceStyle = style
        window.traitOverrides.preferredContentSizeCategory = type
        let host = UIHostingController(rootView: Source(store: store, stack: stack))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        _ = try await element(id: "reader-test-source", in: host.view)
        store.detail = .init(note: try XCTUnwrap(byID["D"]), source: .walk)
        try await body(store, window, host)
    }

    private func presentedReader(from host: UIViewController) async throws -> UIViewController {
        try await eventually("reader presented") {
            guard let reader = host.presentedViewController, !reader.isBeingPresented else { return nil }
            return reader
        }
    }

    private func assertBackToC(store: AppStore, view: UIView) async throws {
        _ = try await element(label: Self.note("D").body, in: view)
        let back = try await element(id: "detail-back-button", in: view)
        _ = try await element(id: "detail-close-button", in: view)
        XCTAssertTrue(back.accessibilityActivate())
        _ = try await element(label: Self.note("C").body, in: view)
        XCTAssertNotNil(store.detail)
        _ = try await element(id: "detail-close-button", in: view)
    }

    private func assertClose(store: AppStore, window: UIWindow, host: UIViewController) async throws {
        let presented = try XCTUnwrap(host.presentedViewController)
        let close = try await element(id: "detail-close-button", in: presented.view)
        XCTAssertTrue(close.accessibilityActivate())
        _ = try await eventually("reader dismissed and source restored") {
            store.detail == nil && host.presentedViewController == nil ? true : nil
        }
        XCTAssertTrue(host.view.window === window)
        _ = try await element(id: "reader-test-source", in: host.view)
    }

    private func element(id: String? = nil, label: String? = nil, in root: UIView) async throws -> NSObject {
        try await eventually(id ?? label ?? "accessibility element") {
            root.window?.layoutIfNeeded()
            var visited = Set<ObjectIdentifier>()
            let identifierSelector = NSSelectorFromString("accessibilityIdentifier")
            @MainActor
            func search(_ object: NSObject) -> NSObject? {
                guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                if let view = object as? UIView, view.isHidden || view.alpha < 0.01 { return nil }
                guard !object.accessibilityElementsHidden else { return nil }
                if object.isAccessibilityElement, label.map({ $0 == object.accessibilityLabel }) ?? true {
                    guard let id else { return object }
                    if (object as? any UIAccessibilityIdentification)?.accessibilityIdentifier == id { return object }
                    if object.responds(to: identifierSelector),
                       let identifier = object.value(forKey: "accessibilityIdentifier") as? String,
                       !identifier.isEmpty, identifier == id {
                        return object
                    }
                }
                var children = object.accessibilityElements ?? []
                if children.isEmpty {
                    let count = object.accessibilityElementCount()
                    if count > 0 && count != NSNotFound {
                        children = (0..<count).compactMap { object.accessibilityElement(at: $0) }
                    }
                }
                for case let child as NSObject in children {
                    if let found = search(child) { return found }
                }
                for view in (object as? UIView)?.subviews ?? [] {
                    if let found = search(view) { return found }
                }
                return nil
            }
            return search(root)
        }
    }

    private func eventually<T>(_ description: String, _ find: () -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if let found = find() { return found }
            try await Task.sleep(for: .milliseconds(30))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil as T?, "Timed out waiting for \(description)")
    }
}
