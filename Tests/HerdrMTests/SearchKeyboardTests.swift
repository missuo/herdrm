import XCTest
@testable import herdrm

/// Settings → Appearance → Force Keyboard: ⌘K switches to the chosen keyboard
/// while it is open and puts the user's keyboard back when it closes.
final class SearchKeyboardTests: XCTestCase {
    private final class FakeSources: KeyboardInputSources {
        var current: String?
        var failSelect = false
        private(set) var selected: [String] = []

        init(current: String?) { self.current = current }

        func currentID() -> String? { current }

        func select(_ id: String) -> Bool {
            selected.append(id)
            guard !failSelect else { return false }
            current = id
            return true
        }
    }

    private let us = "com.apple.keylayout.US"
    private let russian = "com.apple.keylayout.Russian"

    private func defaults(enabled: Bool? = nil, layout: String? = nil) throws -> UserDefaults {
        let suite = "SearchKeyboardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        if let enabled { defaults.set(enabled, forKey: SearchKeyboard.enabledKey) }
        if let layout { defaults.set(layout, forKey: SearchKeyboard.layoutKey) }
        return defaults
    }

    // MARK: - Off by default

    func testNothingSwitchesByDefault() throws {
        let sources = FakeSources(current: russian)
        let restore = SearchKeyboard.engage(defaults: try defaults(), sources: sources)

        XCTAssertNil(restore)
        XCTAssertTrue(sources.selected.isEmpty)
    }

    func testEnabledWithBlankLayoutNeverSwitches() throws {
        let sources = FakeSources(current: russian)
        let restore = SearchKeyboard.engage(defaults: try defaults(enabled: true, layout: ""), sources: sources)

        XCTAssertNil(restore)
        XCTAssertTrue(sources.selected.isEmpty)
    }

    func testALayoutChosenWhileTheOptionIsOffNeverSwitches() throws {
        let sources = FakeSources(current: russian)
        let restore = SearchKeyboard.engage(defaults: try defaults(enabled: false, layout: us), sources: sources)

        XCTAssertNil(restore)
        XCTAssertTrue(sources.selected.isEmpty)
    }

    // MARK: - Switching

    func testOpeningSwitchesToTheChosenLayoutAndClosingRestoresTheOldOne() throws {
        let sources = FakeSources(current: russian)
        let restore = SearchKeyboard.engage(defaults: try defaults(enabled: true, layout: us), sources: sources)

        XCTAssertEqual(sources.current, us)
        XCTAssertEqual(restore, russian)

        SearchKeyboard.release(restore, sources: sources)
        XCTAssertEqual(sources.current, russian)
    }

    func testAlreadyOnTheChosenLayoutChangesNothingAndRestoresNothing() throws {
        let sources = FakeSources(current: us)
        let restore = SearchKeyboard.engage(defaults: try defaults(enabled: true, layout: us), sources: sources)

        XCTAssertNil(restore)
        XCTAssertTrue(sources.selected.isEmpty)
    }

    func testAFailedSwitchLeavesNothingToRestore() throws {
        let sources = FakeSources(current: russian)
        sources.failSelect = true
        let restore = SearchKeyboard.engage(defaults: try defaults(enabled: true, layout: us), sources: sources)

        XCTAssertNil(restore)
        XCTAssertEqual(sources.current, russian)
    }

    func testReleasingWithNothingToRestoreDoesNotTouchTheKeyboard() {
        let sources = FakeSources(current: us)
        SearchKeyboard.release(nil, sources: sources)

        XCTAssertTrue(sources.selected.isEmpty)
    }

    // MARK: - Dropdown choices

    func testChoicesAreTheInstalledKeyboards() {
        let installed = [KeyboardLayout(id: us, name: "U.S."), KeyboardLayout(id: russian, name: "Russian")]

        XCTAssertEqual(SearchKeyboard.choices(installed: installed, selected: us).map(\.id), [us, russian])
    }

    func testAChosenKeyboardThatIsNoLongerInstalledStaysSelectable() {
        let installed = [KeyboardLayout(id: us, name: "U.S.")]
        let choices = SearchKeyboard.choices(installed: installed, selected: "com.apple.keylayout.Gone")

        XCTAssertEqual(choices.map(\.id), [us, "com.apple.keylayout.Gone"])
    }

    func testNothingStoredYetAddsNoPhantomChoice() {
        let installed = [KeyboardLayout(id: us, name: "U.S.")]

        XCTAssertEqual(SearchKeyboard.choices(installed: installed, selected: "").map(\.id), [us])
    }

    // MARK: - Default keyboard

    func testTheDefaultIsUSWhenInstalled() {
        let installed = [KeyboardLayout(id: russian, name: "Russian"), KeyboardLayout(id: us, name: "U.S.")]

        XCTAssertEqual(SearchKeyboard.defaultLayoutID(installed: installed), us)
    }

    func testTheDefaultIsTheFirstKeyboardWhenThereIsNoUS() {
        let installed = [KeyboardLayout(id: russian, name: "Russian"), KeyboardLayout(id: "com.apple.keylayout.German", name: "German")]

        XCTAssertEqual(SearchKeyboard.defaultLayoutID(installed: installed), russian)
    }

    func testThereIsNoDefaultWithoutKeyboards() {
        XCTAssertNil(SearchKeyboard.defaultLayoutID(installed: []))
    }

    // MARK: - The real system

    func testTheSystemListNamesTheKeyboardsAndIncludesTheOneInUse() throws {
        let installed = SystemKeyboardInputSources.installed()
        let current = try XCTUnwrap(SystemKeyboardInputSources().currentID(), "no current keyboard")

        XCTAssertFalse(installed.isEmpty)
        XCTAssertTrue(installed.allSatisfy { !$0.name.isEmpty }, "\(installed)")
        XCTAssertTrue(installed.contains { $0.id == current }, "\(current) not in \(installed)")
    }

    func testSelectingTheKeyboardInUseSucceedsAndAnUnknownOneFails() throws {
        let sources = SystemKeyboardInputSources()
        let current = try XCTUnwrap(sources.currentID())

        XCTAssertTrue(sources.select(current))
        XCTAssertFalse(sources.select("com.example.keylayout.DoesNotExist"))
    }
}
