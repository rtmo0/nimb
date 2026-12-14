//
//  ScreenshotDemo.swift
//  Nimb
//
//  Debug builds only: `NIMB_DEMO=chat` or `call` opens the Call Assistant mid-call and the
//  chat mid-answer with made-up content, for the README's screenshots. No
//  real chat, call or account is shown.
//

#if DEBUG
import Foundation

@MainActor
enum ScreenshotDemo {
    /// `NIMB_DEMO=chat` or `NIMB_DEMO=call`: one window, tall enough to show it all.
    static func show() {
        switch ProcessInfo.processInfo.environment["NIMB_DEMO"] {
        case "chat":
            WindowStack.shared.setPreferredHeight(600, rank: 2)
            AssistantPanelController.shared.show()
            // After the window has its size, so the conversation scrolls into place.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { AssistantPanelController.shared.session.loadDemo() }
        case "call":
            WindowStack.shared.setPreferredHeight(600, rank: 3)
            CallPanelController.shared.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { CallPanelController.shared.session.loadDemo() }
        default:
            break
        }
    }
}

extension AssistantSession {
    func loadDemo() {
        clearChat()
        showsHistory = false
        let question = AIChatMessage(role: .user, text: "Почему мой SwiftUI-список тормозит при прокрутке 5000 строк?")
        var answer = AIChatMessage(role: .assistant, text: """
        Чаще всего тормозит не сам `List`, а то, что делается в каждой строке. Проверьте по порядку:

        1. **Стабильные id.** `ForEach(items, id: \\.self)` на изменяемых данных пересоздаёт строки. Нужен `Identifiable` с постоянным `id`.
        2. **Работа в `body`.** Форматирование дат, сортировку и фильтры вынесите в модель: `body` вызывается при каждой прокрутке.
        3. **Картинки.** Уменьшайте и декодируйте их заранее, не на главном потоке.
        4. **Замер.** Instruments → SwiftUI покажет, какие представления пересчитываются чаще всего.
        """)
        answer.thinking = """
        Пользователь спрашивает про медленную прокрутку большого списка. Обычно причина в одном из трёх: SwiftUI теряет идентичность строк, в body идут тяжёлые вычисления или картинки декодируются на главном потоке.

        5000 строк List выдерживает сам по себе, значит дело скорее в содержимом строк. Начну с самой частой причины — нестабильных id — и закончу тем, как это замерить.
        """
        answer.thinkingDuration = 14
        replaceMessagesForDemo([question, answer])
    }
}

extension CallAssistantSession {
    func loadDemo() {
        context = "Собеседование: iOS-разработчик"
        let start = Date().addingTimeInterval(-6 * 60 - 12)
        loadDemoState(
            startedAt: start,
            segments: [
                CallSegment(speaker: .them, text: "Thanks for joining. Could you walk me through how you'd build a SwiftUI app that has to work offline?",
                            time: start.addingTimeInterval(250), language: "en",
                            translation: "Спасибо, что присоединились. Расскажите, как бы вы построили SwiftUI-приложение, которое должно работать офлайн?"),
                CallSegment(speaker: .me, text: "Sure. I'd keep a local store as the source of truth and sync with the server in the background.",
                            time: start.addingTimeInterval(268), language: "en"),
                CallSegment(speaker: .them, text: "Makes sense. And what happens when the same record is edited on two devices?",
                            time: start.addingTimeInterval(352), language: "en",
                            translation: "Логично. А что происходит, когда одну и ту же запись меняют на двух устройствах?"),
            ],
            hints: [
                CallHint(text: "**Офлайн:** локальная база — источник правды, сеть только синхронизирует.",
                         time: start.addingTimeInterval(256)),
                CallHint(text: "**Конфликты:** версия у каждой записи, *last-write-wins* для простых полей, спорное — показать пользователю.",
                         time: start.addingTimeInterval(358)),
            ]
        )
    }
}
#endif
