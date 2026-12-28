import Testing
@testable import EvaCore

@Suite struct RussianTests {
    @Test(arguments: [
        ("Стоп.", "stop"),
        ("Ну, хватит!", "stop"),
        ("Отмена", "cancel"),
        ("Открой калькулятор.", "open calculator"),
        ("Открой, пожалуйста, калькулятор", "open calculator"),
        ("Открой калькулятор, пожалуйста.", "open calculator"),
        ("Слушай, можешь открыть Ютуб?", "open youtube"),
        ("Открой YouTube.", "open youtube"),
        ("Запусти Visual Studio Code", "open visual studio code"),
        ("Перейди на habr.com", "open habr.com"),
        ("Открой папку загрузки", "open downloads"),
        ("Прокрути вниз.", "scroll down"),
        ("Прокрутим вниз.", "scroll down"),
        ("Прокрути ещё вниз", "scroll down"),
        ("Прокрути страницу в самый низ", "scroll to the bottom"),
        ("Вернись в YouTube", "go back to youtube"),
        ("Отмени последнее действие", "undo"),
        ("Закрой вкладку", "close tab"),
    ])
    func completeCommandsMapToKnownEnglishOnes(ru: String, en: String) {
        #expect(Russian.command(ru) == en)
    }

    @Test(arguments: [
        "stop",
        "open calculator",
        "",
        "Нарисуй дом с красной крышей",
        "Открой видео про котов",
        "Открой настройки браузера",
        "Открой ютуб и найди урок по гитаре",
        "Открой https://example.com/Path",
        "Стопка книг",
        "Закрой это окно",
    ])
    func everythingElseIsLeftToTheModel(text: String) {
        #expect(Russian.command(text) == nil)
    }

    @Test func openingsKeepTheRestOfTheSentence() {
        for (ru, en) in [
        ("Сделай её красной", "make it красной"),
        ("И добавь трубу", "and добавь трубу"),
        ("И открой YouTube", "and open youtube"),
        ("Забудь это, открой Paint", "scratch that, открой paint"),
        ("Не надо закрывать окно", "don't закрывать окно"),
        ("Подожди, не то", "wait, не то"),
        ("А потом открой почту", "and then открой почту"),
        ] {
            #expect(Russian.lead(ru) == en, "\(ru)")
        }
        #expect(Russian.lead("Игра началась") == nil)
        #expect(Russian.lead("make it red") == nil)
    }

    @Test func matchingIsFarBelowOneAudioFrame() {
        let text = "Слушай, нарисуй большой дом с красной крышей и двумя окнами"
        var matched = 0
        let total = ContinuousClock().measure {
            for _ in 0..<1_000 where Russian.interpret(text) != nil { matched += 1 }
        }
        #expect(matched == 0)
        let each = total / 1_000
        print("interpret: \(each) per call")
        // One microphone frame is 32 ms.
        #expect(each < .milliseconds(1))
    }

    @Test func incompleteSpeechWaitsForItsObject() {
        #expect(Russian.isFiller("Ну,") && Russian.isFiller("эм"))
        #expect(!Russian.isFiller("калькулятор") && !Russian.isFiller("um"))
        #expect(Russian.isUnfinished("Можешь нарисовать... нарисуй") && Russian.isUnfinished("Открой"))
        #expect(!Russian.isUnfinished("Скопируй") && !Russian.isUnfinished("Нарисуй дом"))
        #expect(Russian.mayContinue("Открой настройки.") && !Russian.mayContinue("Открой калькулятор."))
        #expect(!Russian.mayContinue("open settings"))
    }
}
