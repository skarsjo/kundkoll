import Foundation

/// `--prov-sammanfattning <mötesmapp>`: skickar exakt det sammanfattningen
/// skickar och visar hur svaret såg ut — utan att skriva något i mappen
/// och utan att skriva ut mötets innehåll. Bara siffror: fönster, tokens,
/// varför svaret slutade, andel blanktecken, och hur många punkter varje
/// lista fick mot hur många av dem som var unika.
///
/// Kör det från appens binär, så att modellvalet läses ur appens
/// inställningar.
enum Sammanfattningsprov {

    @MainActor
    static func kör(mapp: URL) async -> Int32 {
        guard let data = try? Data(contentsOf: mapp.appending(path: "möte.json")),
              let inspelning = try? JSONDecoder.kundkoll.decode(Inspelning.self, from: data) else {
            print("Hittar ingen läsbar möte.json i \(mapp.path)")
            return 1
        }
        let val = await Chatt().modellval
        guard let adress = Sammanfattare.ollamaAdress(för: val) else {
            print("Modellvalet går inte till Ollama (\(val.leverantör), \(val.modell)); provet gäller bara Ollama.")
            return 1
        }
        let uppdrag = Sammanfattare.uppdrag(för: inspelning, kund: inspelning.kund)
        print("Modell: \(val.modell)")
        print("Repliker: \(inspelning.yttranden.count), uppdrag: \(uppdrag.count) tecken, "
              + "fönster: \(Sammanfattare.fönster(för: uppdrag)), svarsutrymme: \(Sammanfattare.svarsutrymme)")

        let start = Date()
        let svar: Sammanfattare.Ollamasvar
        do {
            svar = try await Sammanfattare.frågaOllama(uppdrag, modell: val.modell, adress: adress)
        } catch {
            print("Gick inte: \(error.localizedDescription)")
            return 1
        }
        let blanka = svar.text.filter(\.isWhitespace).count
        print("Tokens in: \(svar.promptTokens.map(String.init) ?? "?"), ut: \(svar.svarsTokens.map(String.init) ?? "?"), "
              + "slutade: \(svar.avklippt ? "utrymmet tog slut" : "klart"), \(Int(Date().timeIntervalSince(start))) s")
        print("Svar: \(svar.text.count) tecken, \(svar.text.isEmpty ? 0 : blanka * 100 / svar.text.count) % blanktecken")

        // Råa listor, före dubblettrensningen, så att en upprepning syns.
        if let json = try? JSONSerialization.jsonObject(with: Data(svar.text.utf8)) as? [String: Any] {
            for nyckel in ["beslut", "åtaganden", "öppet"] {
                let lista = (json[nyckel] as? [Any]) ?? []
                let unika = Set(lista.map { "\($0)" }).count
                print("  \(nyckel): \(lista.count) punkter, \(unika) unika")
            }
            print("  kärna: \((json["kärna"] as? String)?.count ?? 0) tecken")
        } else {
            print("  svaret är inte hel JSON")
        }
        do {
            let s = try Sammanfattare.tolka(svar)
            print("Tolkas: ja — \(s.beslut.count) beslut, \(s.åtaganden.count) åtaganden, \(s.öppet.count) öppna")
            return 0
        } catch {
            print("Tolkas: nej — \(error.localizedDescription.prefix(80))")
            return 1
        }
    }
}
