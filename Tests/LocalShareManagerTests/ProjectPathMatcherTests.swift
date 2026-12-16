import XCTest
@testable import LocalShareManager

final class ProjectPathMatcherTests: XCTestCase {
    func testMatchesExactProjectDirectory() {
        XCTAssertTrue(ProjectPathMatcher.isSameOrDescendant("/tmp/site", of: "/tmp/site"))
    }

    func testMatchesDescendantDirectory() {
        XCTAssertTrue(ProjectPathMatcher.isSameOrDescendant("/tmp/site/packages/web", of: "/tmp/site"))
    }

    func testNormalizesTrailingSlashOnProjectDirectory() {
        XCTAssertTrue(ProjectPathMatcher.isSameOrDescendant("/tmp/site", of: "/tmp/site/"))
    }

    func testDoesNotMatchSiblingWithSharedStringPrefix() {
        XCTAssertFalse(ProjectPathMatcher.isSameOrDescendant("/tmp/site-old", of: "/tmp/site"))
    }

    func testNormalizesDotSegments() {
        XCTAssertTrue(ProjectPathMatcher.isSameOrDescendant("/tmp/site/packages/../web", of: "/tmp/site/web"))
    }

    func testParsesLsofNameFieldInsteadOfSubstringMatching() {
        XCTAssertTrue(ProjectPathMatcher.lsofOutput("p123\nfcwd\nn/tmp/site\n", belongsToProjectAt: "/tmp/site"))
        XCTAssertFalse(ProjectPathMatcher.lsofOutput("p123\nfcwd\nn/tmp/site-old\n", belongsToProjectAt: "/tmp/site"))
        XCTAssertFalse(ProjectPathMatcher.lsofOutput("p123\nfcwd\nn/tmp/other\n", belongsToProjectAt: "/tmp/site"))
    }
}
