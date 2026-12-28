/// Russian command phrases, mapped onto the English ones the local matchers already know.
///
/// Every function ignores text without Cyrillic, so English input takes the same path as before.
/// Only matchers use the result. The model always receives the user's own words.
public enum Russian {
    /// Phrases that mean the same thing as a whole utterance.
    /// A bare "отмени" is not a hard cancel: it is also how "отмени последнее действие" (undo) starts.
    private static let phrases: [(String, [String])] = [
        ("stop", ["стоп", "стой", "хватит", "остановись", "прекрати"]),
        ("cancel", ["отмена"]),
        ("stop everything", ["останови все", "отмени все", "отмена всего"]),
        ("wait", ["подожди", "погоди", "постой", "секунду", "минутку", "подожди секунду", "подожди минутку"]),
        ("scratch that", ["отмени", "отмени это", "забудь", "забудь это", "забудь об этом", "забудь про это"]),
        ("never mind", ["не надо", "не нужно", "проехали", "неважно"]),
        ("cancel previous task", ["отмени предыдущую задачу", "отмени прошлую задачу", "забудь предыдущую задачу"]),
        ("cancel first task", ["отмени первую задачу", "забудь первую задачу"]),
        ("continue", ["продолжай", "продолжи", "дальше"]),
        ("yes", ["да", "ага", "да пожалуйста"]),
        ("no", ["нет"]),
        ("okay", ["хорошо", "ладно", "окей", "ок"]),
        ("go back", ["назад", "вернись", "вернись назад", "на предыдущую страницу"]),
        ("go forward", ["вперед"]),
        ("refresh page", ["обнови", "обнови страницу", "перезагрузи страницу"]),
        ("close tab", ["закрой вкладку", "закрой эту вкладку"]),
        ("new tab", ["новая вкладка", "открой новую вкладку"]),
        ("next tab", ["следующая вкладка", "переключись на следующую вкладку"]),
        ("previous tab", ["предыдущая вкладка", "переключись на предыдущую вкладку"]),
        ("reopen closed tab", ["верни вкладку", "верни закрытую вкладку", "открой закрытую вкладку"]),
        ("undo", ["отмени действие", "отмени последнее действие", "отмени изменение", "верни как было"]),
        ("redo", ["повтори действие", "верни действие"]),
        ("copy", ["копируй", "скопируй", "скопируй это"]),
        ("paste", ["вставь", "вставь это", "вставь сюда"]),
        ("cut", ["вырежи", "вырежи это"]),
        ("select all", ["выдели все", "выбери все"]),
        ("save", ["сохрани", "сохрани это", "сохрани файл"]),
        ("zoom in", ["увеличь масштаб", "приблизь"]),
        ("zoom out", ["уменьши масштаб", "отдали"]),
        ("reset zoom", ["сбрось масштаб", "обычный масштаб"]),
        ("find on page", ["поиск на странице", "найди на странице"]),
        ("press enter", ["нажми энтер", "нажми enter", "нажми ввод"]),
        ("press escape", ["нажми эскейп", "нажми escape", "сними выделение"]),
        ("volume up", ["громче", "сделай громче", "прибавь громкость", "увеличь громкость"]),
        ("volume down", ["тише", "сделай тише", "убавь громкость", "уменьши громкость"]),
        ("next track", ["следующий трек", "следующая песня", "включи следующую песню"]),
        ("previous track", ["предыдущий трек", "предыдущая песня", "включи предыдущую песню"]),
        ("minimize window", ["сверни окно", "сверни это окно"]),
        ("maximize window", ["разверни окно", "разверни это окно", "окно на весь экран"]),
        ("page down", ["страница вниз", "на страницу вниз"]),
        ("page up", ["страница вверх", "на страницу вверх"]),
    ]

    private static let scrollVerbs: [String] = [
        "прокрути", "прокрутим", "прокрутить", "покрути", "крути", "листай", "пролистай", "полистай", "скролль",
    ]

    private static let scroll: [(String, [String])] = [
        ("scroll down", ["вниз", "еще вниз", "вниз еще", "дальше", "ниже"]),
        ("scroll down a bit", ["немного вниз", "чуть вниз", "вниз немного", "чуть ниже", "немного ниже"]),
        ("scroll up", ["вверх", "наверх", "еще вверх", "вверх еще", "выше"]),
        ("scroll up a bit", ["немного вверх", "чуть вверх", "вверх немного", "чуть выше", "немного выше"]),
        ("scroll left", ["влево"]),
        ("scroll right", ["вправо"]),
        ("scroll to the top", ["в начало", "в самое начало", "в самый верх", "до начала"]),
        ("scroll to the bottom", ["в конец", "в самый конец", "в самый низ", "до конца"]),
    ]

    private static let openVerbs: [String] = [
        "открой", "откройте", "открыть", "запусти", "запустите", "запустить", "зайди в", "зайди на", "перейди в", "перейди на",
    ]

    private static let returnVerbs: [String] = [
        "вернись в", "вернись на", "вернись к", "переключись на", "переключись в",
    ]

    private static let targets: [(String, [String])] = [
        ("calculator", ["калькулятор"]),
        ("notepad", ["блокнот"]),
        ("explorer", ["проводник"]),
        ("settings", ["настройки", "параметры", "настройки windows", "параметры windows"]),
        ("terminal", ["терминал"]),
        ("paint", ["пейнт"]),
        ("blender", ["блендер"]),
        ("spotify", ["спотифай"]),
        ("discord", ["дискорд"]),
        ("browser", ["браузер"]),
        ("downloads", ["загрузки", "папку загрузки"]),
        ("documents", ["документы", "папку документы"]),
        ("desktop", ["рабочий стол"]),
        // "открой видео" usually goes on: "... про котов". Require the word "folder" here.
        ("pictures", ["папку изображения", "папку картинки"]),
        ("videos", ["папку видео"]),
        ("music", ["папку музыка", "папку музыку"]),
        ("youtube", ["ютуб", "ютьюб"]),
        ("google", ["гугл"]),
        ("google docs", ["гугл документы", "гугл докс"]),
        ("google sheets", ["гугл таблицы"]),
        ("google slides", ["гугл презентации"]),
        ("google drive", ["гугл диск"]),
        ("google calendar", ["гугл календарь"]),
        ("google maps", ["гугл карты"]),
        ("gmail", ["джимейл"]),
        ("github", ["гитхаб"]),
        ("whatsapp", ["ватсап", "вотсап", "вацап"]),
        ("wikipedia", ["википедию"]),
    ]

    /// Openings that decide how the rest of the sentence relates to the running task. Longer ones first.
    private static let leads: [(String, String)] = [
        ("пока это загружается", "while that loads"),
        ("пока загружается", "while that loads"),
        ("пока это грузится", "while that loads"),
        ("пока грузится", "while that loads"),
        ("тем временем", "in the meantime"),
        ("после этого", "and then"),
        ("а потом", "and then"),
        ("и потом", "and then"),
        ("а затем", "and then"),
        ("потом", "then"),
        ("затем", "then"),
        ("нет, подожди", "no, wait"),
        ("нет подожди", "no wait"),
        ("подожди", "wait"),
        ("погоди", "wait"),
        ("постой", "wait"),
        ("на самом деле", "actually"),
        ("забудь об этом", "scratch that"),
        ("забудь про это", "scratch that"),
        ("забудь это", "scratch that"),
        ("отмени это", "scratch that"),
        ("отмени", "cancel"),
        ("забудь", "forget"),
        // "не надо закрывать окно" must never turn into "never mind, close the window".
        ("не надо", "don't"),
        ("не нужно", "don't"),
        ("не делай", "don't do"),
        ("я имел в виду", "i meant"),
        ("я имела в виду", "i meant"),
        ("я имею в виду", "i mean"),
        ("сделай его", "make it"),
        ("сделай ее", "make it"),
        ("сделай это", "make it"),
        ("сделай их", "make it"),
        ("измени", "change the"),
        ("поменяй", "change the"),
        ("используй", "use"),
        ("теперь", "now"),
        ("вместо этого", "instead"),
        ("также", "also"),
        ("еще", "also"),
        ("и", "and"),
        ("но", "but"),
        ("с", "with"),
        ("нет", "no"),
    ]

    private static let fillers: [String] = [
        "ну", "э", "ээ", "эээ", "эм", "эмм", "мм", "ммм", "хм", "так", "вот", "слушай", "пожалуйста", "короче", "типа",
        "значит", "окей", "ок", "давай", "можешь", "мог", "могла", "бы", "ты", "мне", "можно",
    ]

    private static let weakWords: [String] = [
        "а", "и", "в", "во", "на", "к", "с", "по", "я", "хочу", "чтобы", "это", "этот", "эту", "как", "же", "там", "тут",
    ]

    private static let bareVerbs: [String] = [
        "открой", "откройте", "запусти", "закрой", "нарисуй", "создай", "построй", "добавь", "нажми", "кликни", "напиши",
        "напечатай", "введи", "найди", "поищи", "включи", "поставь", "покажи", "посмотри", "прокрути", "перетащи",
        "скопируй", "вставь", "отправь", "сделай", "перейди", "зайди", "выдели", "вернись", "переключись",
    ]

    private static func hasCyrillic(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }

    private static func normalize(_ s: String) -> String {
        s.trimmed()
            .trimmingScalarsEnd { ".!?,…".unicodeScalars.contains($0) }
            .lowercased()
            .replacingText("ё", with: "е")
    }

    /// The rest of `text` after the whole word or phrase `prefix`.
    private static func after(_ text: Substring, _ prefix: String) -> Substring? {
        guard let rest = text.strippingPrefix(prefix) else { return nil }
        return rest.unicodeScalars.first?.isAlphanumeric == true ? nil : rest
    }

    private static func after(_ text: Substring, anyOf prefixes: [String]) -> Substring? {
        for p in prefixes {
            if let rest = after(text, p) { return rest }
        }
        return nil
    }

    private static func withoutFillers(_ clean: String) -> Substring {
        var text = clean[...]
        while let found = after(text, anyOf: fillers) {
            let rest = found.trimmingScalarsStart { " ,.-".unicodeScalars.contains($0) }
            if rest.isEmpty { break }
            text = rest
        }
        return (text.strippingSuffix(" пожалуйста") ?? text).trimmingScalarsEnd { $0 == " " || $0 == "," }
    }

    private static func lookup(_ table: [(String, [String])], _ text: some StringProtocol) -> String? {
        table.first { $0.1.contains { $0 == text } }?.0
    }

    private static func target(_ raw: Substring) -> String? {
        let text = raw.trimmed()
        if let known = lookup(targets, text) { return known }
        var name = text[...]
        for p in ["приложение ", "программу ", "сайт "] {
            if let rest = text.strippingPrefix(p) {
                name = rest
                break
            }
        }
        // Speech recognition writes most brands in Latin letters. Leave URLs alone: their case matters.
        if !name.isEmpty, name.utf8.allSatisfy({ $0 < 128 }), !name.containsText("://") { return String(name) }
        return lookup(targets, name)
    }

    /// The English command for a complete Russian one: "Открой, пожалуйста, калькулятор." -> "open calculator".
    /// `nil` when the text is not Russian or not a known command.
    public static func command(_ raw: String) -> String? {
        guard hasCyrillic(raw) else { return nil }
        let clean = normalize(raw)
            .replacingText(", пожалуйста,", with: "")
            .replacingText(" пожалуйста ", with: " ")
        // "Окей" and "давай" are fillers in front of a command and answers on their own.
        if let english = lookup(phrases, clean) { return english }
        let text = withoutFillers(clean)
        if let english = lookup(phrases, text) { return english }
        if let found = after(text, anyOf: scrollVerbs) {
            let rest = found.trimmed()
            return lookup(scroll, rest.strippingPrefix("страницу ") ?? rest[...])
        }
        if let rest = after(text, anyOf: returnVerbs) {
            return target(rest).map { "go back to \($0)" }
        }
        guard let found = after(text, anyOf: openVerbs) else { return nil }
        let rest = found.trimmingScalarsStart { $0.properties.isWhitespace }
        return target(rest.strippingPrefix("мне ") ?? rest).map { "open \($0)" }
    }

    /// Translate only the opening of a longer sentence: "сделай её красной" -> "make it красной".
    public static func lead(_ raw: String) -> String? {
        guard hasCyrillic(raw) else { return nil }
        let text = withoutFillers(normalize(raw))
        for (russian, english) in leads {
            guard let rest = after(text, russian) else { continue }
            // "и открой ..." starts another task, "и добавь ..." refines this one.
            if english == "and" || english == "also",
               let tail = after(rest.trimmingScalarsStart { $0.properties.isWhitespace }, anyOf: openVerbs) {
                return "\(english) open\(tail)"
            }
            return "\(english)\(rest)"
        }
        return nil
    }

    /// The command, or failing that the sentence with a translated opening.
    public static func interpret(_ raw: String) -> String? { command(raw) ?? lead(raw) }

    /// Words that carry no request of their own.
    public static func isFiller(_ word: String) -> Bool {
        let word = normalize(word)
        return fillers.contains(word) || weakWords.contains(word)
    }

    /// Verbs that need an object before there is anything to do.
    public static func isBareVerb(_ word: String) -> Bool { bareVerbs.contains(normalize(word)) }

    /// The speaker paused before naming the object.
    public static func isUnfinished(_ text: String) -> Bool {
        text.splitWhitespace().last.map(isBareVerb) == true && command(text) == nil
    }

    /// "Открой настройки" may continue with "... браузера". Wait for the end of the phrase.
    public static func mayContinue(_ raw: String) -> Bool {
        guard let c = command(raw) else { return false }
        return ["settings", "documents", "downloads", "desktop"].contains { c.endsWith($0) }
    }
}
