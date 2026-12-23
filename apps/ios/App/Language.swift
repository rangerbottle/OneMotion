import SwiftUI

/// The UI locale is independent of the language of stored logs, profile data
/// and model identifiers. SwiftUI reads it for every sheet and system control.
@MainActor @Observable
final class AppLanguage {
    static let shared = AppLanguage()
    private static let key = "onemotion.language"
    var code: String {
        didSet { UserDefaults.standard.set(code, forKey: Self.key) }
    }
    var chinese: Bool { code == "zh" }
    var locale: Locale { Locale(identifier: chinese ? "zh-Hans" : "en") }
    private let translations = Bundle.main.path(forResource: "zh-Hans", ofType: "lproj").flatMap(Bundle.init(path:))

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.key)
        if let saved, saved == "zh" || saved == "en" {
            code = saved
        } else {
            code = Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "zh" : "en"
        }
    }

    func text(_ key: String) -> String {
        guard chinese else { return key }
        if let value = lookup(key) { return value }
        // Persisted coaching contains complete sentences with measured values.
        // A template must match all the text to qualify for substitution.
        guard key.contains(" "), key.contains(where: \.isLetter) else { return key }
        if let result = measured(key) { return result }
        let parts = key.components(separatedBy: ". ")
        guard parts.count > 1 else { return key }
        let sentences = parts.enumerated().map { i, part in
            let line = i == parts.count - 1 ? part : part + "."
            return lookup(line) ?? measured(line)
        }
        return sentences.allSatisfy { $0 != nil } ? sentences.compactMap { $0 }.joined() : key
    }

    private func lookup(_ key: String) -> String? {
        let value = translations?.localizedString(forKey: key, value: key, table: nil)
        return value == key ? nil : value
    }

    private func measured(_ line: String) -> String? {
        let matches = line.matches(of: /[0-9]+(\.[0-9]+)?/)
        guard !matches.isEmpty else { return nil }
        var pattern = line
        for (i, match) in matches.enumerated().reversed() {
            pattern.replaceSubrange(match.range, with: "{\(i)}")
        }
        guard var result = lookup(pattern) else { return nil }
        for (i, match) in matches.enumerated() {
            result = result.replacingOccurrences(of: "{\(i)}", with: String(line[match.range]))
        }
        return result
    }
}

@MainActor func appText(_ key: String) -> String {
    AppLanguage.shared.text(key)
}

struct LanguageSwitch: View {
    private var language: AppLanguage { .shared }

    var body: some View {
        Button {
            language.code = language.chinese ? "en" : "zh"
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: "中").foregroundStyle(language.chinese ? Color.orangeCourt : .secondary)
                Divider().frame(height: 12)
                Text(verbatim: "EN").foregroundStyle(language.chinese ? Color.secondary : .orangeCourt)
            }
            .font(.caption.bold()).dynamicTypeSize(...DynamicTypeSize.xLarge)
            .frame(minWidth: 52, minHeight: 44).contentShape(.rect)
        }
        .accessibilityIdentifier("languageSwitch")
        .accessibilityLabel("Change language")
        .accessibilityValue(Text(verbatim: language.chinese ? "简体中文" : "English"))
    }
}

struct LanguagePicker: View {
    var body: some View {
        @Bindable var language = AppLanguage.shared
        Picker("Language", selection: $language.code) {
            Text(verbatim: "简体中文").tag("zh")
            Text(verbatim: "English").tag("en")
        }
    }
}
