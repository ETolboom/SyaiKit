import Foundation

extension String {
    init(localized key: String.LocalizationValue, comment: StaticString = "") {
        self.init(localized: key, bundle: Bundle(for: SyaiCGMManager.self), comment: comment)
    }
}
