import CCHCore
import SwiftUI

extension AppModel {
    var interfaceLocale: Locale {
        switch global.interfaceLanguage {
        case "zh": return Locale(identifier: "zh-Hans")
        case "en": return Locale(identifier: "en")
        default: return Locale(identifier: Locale.preferredLanguages.first ?? "zh-Hans")
        }
    }

    func words(_ chinese: String, _ english: String) -> String {
        interfaceLocale.language.languageCode?.identifier == "en" ? english : chinese
    }

    func interfaceText(_ chinese: String) -> String {
        guard interfaceLocale.language.languageCode?.identifier == "en",
              let path = Bundle.main.path(forResource: "en", ofType: "lproj"),
              let bundle = Bundle(path: path) else { return chinese }
        return bundle.localizedString(forKey: chinese, value: chinese, table: nil)
    }

    func setInterfaceLanguage(_ value: String) {
        global.interfaceLanguage = ["en", "zh"].contains(value) ? value : nil
        store.saveState(global)
    }
}

struct InterfaceLanguagePicker: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Menu {
            Picker("Language", selection: Binding(get: { model.global.interfaceLanguage ?? "system" },
                                                   set: model.setInterfaceLanguage)) {
                Text(model.words("跟随系统", "System default")).tag("system")
                Text(verbatim: "简体中文").tag("zh")
                Text(verbatim: "English").tag("en")
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label(model.words("语言", "Language"), systemImage: "globe")
        }
        .help("语言 / Language")
        .accessibilityIdentifier("interface.language")
    }
}
