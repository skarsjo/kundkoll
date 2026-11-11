import Foundation

/// Vad ett möte landade i.
///
/// Ett fyrtio minuter långt samtal blir fyra hundra rader transkript. Det man
/// behöver därifrån är tre saker: vad beslutades, vad lovade jag, och vad är
/// fortfarande öppet. Resten är underlag man går tillbaka till vid behov.
struct Mötessammanfattning: Codable, Hashable {
    var kärna: String
    var beslut: [String]
    var åtaganden: [Åtagande]
    var öppet: [String]
    var skriven = Date()

    struct Åtagande: Codable, Hashable, Identifiable {
        var id = UUID()
        var vad: String
        /// Vem som ska göra det, med namnet som står i transkriptet.
        var vem: String?
        /// När, som det sades — "före fredag", "nästa vecka".
        var när: String?
        /// När som ett riktigt datum, när modellen kunde räkna ut det.
        var senast: Date?
        var klart = false

        init(id: UUID = UUID(), vad: String, vem: String? = nil,
             när: String? = nil, senast: Date? = nil, klart: Bool = false) {
            self.id = id
            self.vad = vad
            self.vem = vem
            self.när = när
            self.senast = senast
            self.klart = klart
        }

        /// Skriven för hand: se `Inspelning`.
        init(from avkodare: Decoder) throws {
            let c = try avkodare.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            vad = try c.decodeIfPresent(String.self, forKey: .vad) ?? ""
            vem = try c.decodeIfPresent(String.self, forKey: .vem)
            när = try c.decodeIfPresent(String.self, forKey: .när)
            senast = try c.decodeIfPresent(Date.self, forKey: .senast)
            klart = try c.decodeIfPresent(Bool.self, forKey: .klart) ?? false
        }
    }

    var tom: Bool { beslut.isEmpty && åtaganden.isEmpty && öppet.isEmpty }

    init(kärna: String, beslut: [String], åtaganden: [Åtagande],
         öppet: [String], skriven: Date = Date()) {
        self.kärna = kärna
        self.beslut = beslut
        self.åtaganden = åtaganden
        self.öppet = öppet
        self.skriven = skriven
    }

    /// Ligger inne i möte.json. Faller den går hela inspelningen förlorad ur
    /// listan, så den läses lika försiktigt som inspelningen själv.
    init(from avkodare: Decoder) throws {
        let c = try avkodare.container(keyedBy: CodingKeys.self)
        kärna = try c.decodeIfPresent(String.self, forKey: .kärna) ?? ""
        beslut = try c.decodeIfPresent([String].self, forKey: .beslut) ?? []
        åtaganden = try c.decodeIfPresent([Åtagande].self, forKey: .åtaganden) ?? []
        öppet = try c.decodeIfPresent([String].self, forKey: .öppet) ?? []
        skriven = try c.decodeIfPresent(Date.self, forKey: .skriven) ?? Date()
    }
}

/// Skriver sammanfattningen med den modell som valts för chatten.
actor Sammanfattare {

    private let chatt: Chatt

    init(chatt: Chatt = Chatt()) { self.chatt = chatt }

    /// Ett transkript kan vara långt. Det som betyder något för besluten sägs
    /// nästan alltid i klartext, så hela texten skickas — men kapad, så att en
    /// tre timmar lång inspelning inte spränger fönstret.
    ///
    /// Taket är satt så att uppdraget ryms i Ollamas största fönster
    /// (`fönster(för:)`) med svarsutrymmet kvar: 52 000 tecken blir högst
    /// 26 000 tokens med två tecken per token.
    static let maxTecken = 52_000

    func skriv(för inspelning: Inspelning, kund: String) async throws -> Mötessammanfattning {
        let uppdrag = Self.uppdrag(för: inspelning, kund: kund)
        let val = await chatt.modellval
        if let ollama = Self.ollamaAdress(för: val) {
            var svar = try await Self.frågaOllama(uppdrag, modell: val.modell, adress: ollama)
            // Kapat mitt i: ett nytt försök med annat frö går oftast hela
            // vägen. Först därefter räddas det som finns.
            if svar.avklippt, Self.tolka(svar.text) == nil {
                svar = try await Self.frågaOllama(uppdrag, modell: val.modell, adress: ollama,
                                                 frö: Int.random(in: 1...999_999))
            }
            return try Self.tolka(svar)
        }
        let text = try await chatt.fråga(uppdrag, om: kund, projekt: inspelning.projekt,
                                         träffar: [], historik: []).text
        return try Self.tolka(Ollamasvar(text: text, avklippt: false))
    }

    /// Hur många punkter som får plats i varje lista, och hur långa de får
    /// vara. Ett långt möte med många talare fick qwen3 att skriva lista
    /// efter lista tills svarsutrymmet tog slut, och då fanns ingen
    /// sammanfattning alls. Taken står både i uppdraget och i schemat, som
    /// Ollama håller modellen till.
    enum Tak {
        static let beslut = 10, åtaganden = 12, öppet = 10
        static let kärna = 600, punkt = 200, namn = 60
    }

    static func uppdrag(för inspelning: Inspelning, kund: String) -> String {
        let rader = inspelning.yttranden.map { y in
            "[\(y.tidsstämpel)] \(y.etikett(inspelning.röstnamn, enspårig: inspelning.enspårig)): \(y.text)"
        }
        var text = rader.joined(separator: "\n")
        if text.count > Self.maxTecken {
            // Slutet av ett möte bär besluten; början bär sammanhanget.
            let halva = Self.maxTecken / 2
            text = String(text.prefix(halva)) + "\n\n[…]\n\n" + String(text.suffix(halva))
        }

        let dag: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd"
            f.locale = Locale(identifier: "en_US_POSIX")
            return f.string(from: inspelning.inledd)
        }()
        return """
        Här är transkriptet från ett möte med kunden \(kund), hållet \(dag).

        Sammanfatta det som JSON med exakt dessa fält:

        {
          "kärna": "två eller tre meningar om vad mötet handlade om",
          "beslut": ["det som faktiskt bestämdes"],
          "åtaganden": [{"vad": "…", "vem": "namn eller null", \
        "när": "som det sades, eller null", "senast": "ÅÅÅÅ-MM-DD eller null"}],
          "öppet": ["frågor som lämnades obesvarade"]
        }

        "senast" är sista dagen som ett riktigt datum, räknat från mötesdagen \
        \(dag) — "före fredag" blir fredagens datum. Går det inte att räkna \
        ut, null.

        Ta bara med sådant som verkligen sades. Hellre en tom lista än ett
        påhittat beslut. Skriv på svenska, kort och konkret, utan artigheter.
        Högst \(Tak.beslut) beslut, \(Tak.åtaganden) åtaganden och \(Tak.öppet) \
        öppna frågor — de viktigaste, en gång var. Svara med enbart JSON.

        Transkript:
        \(text)
        """
    }

    /// Tolkar svaret, eller säger varför det inte gick. Ett svar som tog
    /// slut på utrymmet kan ändå bära en hel sammanfattning, följd av
    /// blanktecken — den tas till vara som den är. En sammanfattning som
    /// kapades mitt i räddas fram till sista hela punkten, men säger det:
    /// en tom lista beslut får inte se ut som att inget beslutades.
    static func tolka(_ svar: Ollamasvar) throws -> Mötessammanfattning {
        if let s = tolka(svar.text) { return s }
        if svar.avklippt {
            if let räddad = räddaAvklippt(svar.text), var s = tolka(räddad) {
                s.kärna = [s.kärna, kapadNot].filter { !$0.isEmpty }.joined(separator: " ")
                return s
            }
            throw Fel.avklippt
        }
        throw Fel.otolkbart(svar.text)
    }

    static let kapadNot = "(Svaret kapades — sammanfattningen kan vara ofullständig. Sammanfatta igen för ett nytt försök.)"

    // MARK: - Ollama direkt

    /// Ollamas OpenAI-gränssnitt kör med standardfönstret, ofta 4096 tokens.
    /// Ett transkript på 60 000 tecken kapas då bakifrån och framåt, och med
    /// början försvinner uppdraget — modellen ser bara en bit samtal och
    /// svarar med fritext. qwen3 tänker dessutom högt och kan lägga hela
    /// svarsutrymmet på det. Ollamas eget gränssnitt låter oss sätta fönstret,
    /// stänga av tänkandet och kräva svar enligt ett JSON-schema.
    static func ollamaAdress(för val: Modellval) -> URL? {
        guard val.leverantör == .lokal, let url = val.url, url.port == 11434,
              var delar = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        delar.path = "/api/chat"
        delar.query = nil
        return delar.url
    }

    /// Fönstret räknas fram ur texten, med plats för svaret ovanpå.
    /// Större fönster än nödvändigt kostar minne i onödan.
    ///
    /// Tidigare räknades tre tecken per token. Ett riktigt transkript har
    /// korta repliker, och varje rad bär en tidsstämpel och ett namn: med
    /// qwen3 blev 60 000 tecken 27 600 tokens, i ett fönster på 24 576.
    /// Ollama kapade då uppdraget framifrån i tysthet — instruktionerna
    /// och halva mötet försvann, och svaret gick inte att tolka. Två tecken
    /// per token har marginal.
    static func fönster(för uppdrag: String) -> Int {
        let behov = uppdrag.count / 2 + svarsutrymme
        let steg = 4096
        return min(max(8192, (behov + steg - 1) / steg * steg), 32768)
    }

    /// Tokens som hålls fria för svaret.
    static let svarsutrymme = 4096

    /// Ollama håller modellen till schemat medan den skriver, även
    /// `maxItems` och `maxLength` (provat mot Ollama 0.40). Med taken ryms
    /// också det längsta tillåtna svaret i `svarsutrymme`.
    static let schema: [String: Any] = {
        func text(_ max: Int) -> [String: Any] { ["type": "string", "maxLength": max] }
        func kanskeText(_ max: Int) -> [String: Any] { ["type": ["string", "null"], "maxLength": max] }
        func lista(_ max: Int) -> [String: Any] {
            ["type": "array", "items": text(Tak.punkt), "maxItems": max]
        }
        let åtagande: [String: Any] = [
            "type": "object",
            "properties": ["vad": text(Tak.punkt), "vem": kanskeText(Tak.namn),
                           "när": kanskeText(Tak.namn), "senast": kanskeText(10)] as [String: Any],
            "required": ["vad"],
        ]
        return [
            "type": "object",
            "properties": [
                "kärna": text(Tak.kärna),
                "beslut": lista(Tak.beslut),
                "åtaganden": ["type": "array", "items": åtagande,
                              "maxItems": Tak.åtaganden] as [String: Any],
                "öppet": lista(Tak.öppet),
            ] as [String: Any],
            "required": ["kärna", "beslut", "åtaganden", "öppet"],
        ]
    }()

    /// Det som skickas till Ollama.
    ///
    /// Provtagningen följer Qwen3:s rekommendation för läget utan
    /// tänkande. Den gamla temperaturen 0,2 låg nära girig avkodning, som
    /// Qwen varnar för just därför att den fastnar i upprepningar.
    /// presence_penalty, som Qwen också föreslår, verkar inte i Ollama
    /// 0.40 för qwen3 — samma frö gav samma text med och utan — så taken i
    /// schemat är det som håller svaret kort.
    static func ollamakropp(uppdrag: String, modell: String, frö: Int? = nil) -> [String: Any] {
        var val: [String: Any] = [
            "num_ctx": fönster(för: uppdrag),
            "num_predict": svarsutrymme,
            "temperature": 0.7,
            "top_p": 0.8,
            "top_k": 20,
        ]
        if let frö { val["seed"] = frö }
        return [
            "model": modell,
            "messages": [
                ["role": "system", "content":
                    "Du sammanfattar mötestranskript åt en konsult. Svara alltid med JSON enligt schemat."],
                ["role": "user", "content": uppdrag],
            ],
            "stream": false,
            "format": schema,
            "think": false,
            "options": val,
        ]
    }

    static func frågaOllama(_ uppdrag: String, modell: String, adress: URL,
                            frö: Int? = nil) async throws -> Ollamasvar {
        var r = URLRequest(url: adress)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ollamakropp(uppdrag: uppdrag, modell: modell, frö: frö))
        // Ett långt möte på en laptop kan ta ett par minuter.
        r.timeoutInterval = 600

        let (data, svar): (Data, URLResponse)
        do {
            (data, svar) = try await URLSession.shared.data(for: r)
        } catch {
            throw Fel.nårInteOllama
        }
        guard let http = svar as? HTTPURLResponse, http.statusCode == 200 else {
            throw Fel.frånOllama(String(data: data, encoding: .utf8) ?? "")
        }
        return try svarstext(ur: data)
    }

    /// Modellens svar, och om det tog slut på utrymmet.
    struct Ollamasvar {
        var text: String
        var avklippt: Bool
        var promptTokens: Int? = nil
        var svarsTokens: Int? = nil
    }

    /// Texten i Ollamas svar. Att svaret tog slut på utrymmet avgör inte
    /// ensamt: tidigare kastades då även en hel sammanfattning som följts
    /// av blanktecken. `tolka(_:)` avgör.
    static func svarstext(ur data: Data) throws -> Ollamasvar {
        struct Yttre: Decodable {
            struct M: Decodable { let content: String? }
            let message: M?
            let done_reason: String?
            let prompt_eval_count: Int?
            let eval_count: Int?
        }
        guard let yttre = try? JSONDecoder().decode(Yttre.self, from: data) else {
            throw Fel.otolkbart(String(data: data, encoding: .utf8) ?? "")
        }
        let text = yttre.message?.content ?? ""
        let avklippt = yttre.done_reason == "length"
        guard !text.isEmpty || avklippt else { throw Fel.otolkbart("") }
        return Ollamasvar(text: text, avklippt: avklippt,
                          promptTokens: yttre.prompt_eval_count, svarsTokens: yttre.eval_count)
    }

    /// Stänger en JSON som klipptes mitt i: allt efter sista hela värdet
    /// skärs bort, och klamrarna som står öppna stängs. Ett halvskrivet
    /// åtagande försvinner hellre än att hela sammanfattningen gör det.
    static func räddaAvklippt(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "{") else { return nil }
        var öppna: [Character] = []
        var iSträng = false, escape = false
        var senaste: (slut: String.Index, öppna: [Character])?
        var i = start
        while i < text.endIndex {
            let c = text[i]
            if iSträng {
                if escape { escape = false }
                else if c == "\\" { escape = true }
                else if c == "\"" { iSträng = false }
            } else {
                switch c {
                case "\"": iSträng = true
                case "{", "[": öppna.append(c)
                case "}", "]":
                    guard !öppna.isEmpty else { return nil }
                    öppna.removeLast()
                    if öppna.isEmpty { return String(text[start...i]) }
                case ",": senaste = (i, öppna)
                default: break
                }
            }
            i = text.index(after: i)
        }
        guard let senaste else { return nil }
        let stängning = senaste.öppna.reversed().map { $0 == "{" ? "}" : "]" }.joined()
        return String(text[start..<senaste.slut]) + stängning
    }

    /// Modeller lägger gärna JSON i en kodruta, eller skriver en rad före.
    static func tolka(_ text: String) -> Mötessammanfattning? {
        var rent = text
        // Tänkande modeller (qwen3, deepseek-r1) kan skriva ut sitt
        // resonemang först, och där finns gärna klamrar som stör.
        while let start = rent.range(of: "<think>"),
              let slut = rent.range(of: "</think>", range: start.upperBound..<rent.endIndex) {
            rent.removeSubrange(start.lowerBound..<slut.upperBound)
        }
        rent = rent.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = rent.range(of: "```") {
            rent = String(rent[start.upperBound...])
            if rent.hasPrefix("json") { rent = String(rent.dropFirst(4)) }
            if let slut = rent.range(of: "```") { rent = String(rent[..<slut.lowerBound]) }
        }
        guard let första = rent.firstIndex(of: "{"), let sista = rent.lastIndex(of: "}") else {
            return nil
        }
        rent = String(rent[första...sista])

        struct Rå: Decodable {
            struct Å: Decodable {
                let vad: String?; let vem: String?; let när: String?; let senast: String?
            }
            let kärna: String?
            let beslut: [String]?
            let åtaganden: [Å]?
            let öppet: [String]?
        }
        guard let rå = try? JSONDecoder().decode(Rå.self, from: Data(rent.utf8)) else { return nil }
        // En modell som fastnat skriver samma punkt om och om igen.
        var settaÅtaganden = Set<String>()
        return Mötessammanfattning(
            kärna: rå.kärna ?? "",
            beslut: unika(rå.beslut ?? []),
            åtaganden: (rå.åtaganden ?? []).compactMap { å -> Mötessammanfattning.Åtagande? in
                guard let vad = tomSomNil(å.vad), settaÅtaganden.insert(vad).inserted else { return nil }
                return Mötessammanfattning.Åtagande(vad: vad, vem: tomSomNil(å.vem), när: tomSomNil(å.när),
                      senast: Uppgift.dag(tomSomNil(å.senast)))
            },
            öppet: unika(rå.öppet ?? []))
    }

    private static func unika(_ punkter: [String]) -> [String] {
        var sedda = Set<String>()
        return punkter.filter { sedda.insert($0).inserted }
    }

    private static func tomSomNil(_ s: String?) -> String? {
        guard let s, !s.isEmpty, s.lowercased() != "null" else { return nil }
        return s
    }

    enum Fel: LocalizedError {
        /// Med svaret, så att felet säger vad modellen faktiskt skrev.
        case otolkbart(String)
        case avklippt
        case nårInteOllama
        case frånOllama(String)
        var errorDescription: String? {
            switch self {
            case .otolkbart(let svar):
                svar.isEmpty
                    ? "Sammanfattningen gick inte att tolka: modellen svarade tomt."
                    : "Sammanfattningen gick inte att tolka. Modellen svarade: «\(svar.prefix(160))»"
            case .avklippt:
                "Modellens svar tog slut på utrymmet innan sammanfattningen var klar. "
                    + "Försök igen, eller välj en större modell för chatten."
            case .nårInteOllama: "Ollama svarar inte på 127.0.0.1:11434. Starta den med: ollama serve"
            case .frånOllama(let text): "Ollama svarade med ett fel: \(text.prefix(300))"
            }
        }
    }
}
