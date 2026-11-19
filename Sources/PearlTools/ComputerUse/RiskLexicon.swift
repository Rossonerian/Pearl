import Foundation

/// Label folding used before any risk matching. Labels are attacker-influenced (web pages, documents),
/// so they are normalised before matching: compatibility forms (NFKC), diacritics, zero-width characters,
/// and a small table of Cyrillic and Greek lookalike letters are folded to plain lowercase Latin.
public enum LabelFolding {

    /// Lookalike letters that are mapped to their Latin counterpart (lowercase after folding).
    static let homoglyphs: [Unicode.Scalar: Unicode.Scalar] = {
        let pairs: [(UInt32, Character)] = [
            // Cyrillic lowercase
            (0x0430, "a"), (0x0435, "e"), (0x043E, "o"), (0x0440, "p"), (0x0441, "c"), (0x0443, "y"),
            (0x0445, "x"), (0x0456, "i"), (0x0458, "j"), (0x0455, "s"), (0x04BB, "h"), (0x0501, "d"),
            (0x051B, "q"), (0x051D, "w"),
            // Cyrillic uppercase
            (0x0410, "a"), (0x0412, "b"), (0x0415, "e"), (0x041A, "k"), (0x041C, "m"), (0x041D, "h"),
            (0x041E, "o"), (0x0420, "p"), (0x0421, "c"), (0x0422, "t"), (0x0425, "x"), (0x0423, "y"),
            (0x0406, "i"), (0x0408, "j"), (0x0405, "s"),
            // Greek uppercase
            (0x0391, "a"), (0x0392, "b"), (0x0395, "e"), (0x0396, "z"), (0x0397, "h"), (0x0399, "i"),
            (0x039A, "k"), (0x039C, "m"), (0x039D, "n"), (0x039F, "o"), (0x03A1, "p"), (0x03A4, "t"),
            (0x03A5, "y"), (0x03A7, "x"),
            // Greek lowercase
            (0x03B1, "a"), (0x03BF, "o"), (0x03BD, "v"), (0x03C1, "p"), (0x03B9, "i"), (0x03BA, "k"),
            (0x03C5, "u"), (0x03C4, "t"), (0x03B5, "e"), (0x03F2, "c"),
            // Dotless i
            (0x0131, "i")
        ]
        var table: [Unicode.Scalar: Unicode.Scalar] = [:]
        for (code, latin) in pairs {
            if let from = Unicode.Scalar(code), let to = latin.unicodeScalars.first {
                table[from] = to
            }
        }
        return table
    }()

    /// Zero-width and invisible characters that can split a word without showing it.
    static let invisibleScalars: Set<UInt32> = [0x00AD, 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF, 0x200E, 0x200F]

    /// NFKC, diacritic and case folding, invisible-character removal, homoglyph folding, whitespace collapse.
    public static func fold(_ raw: String) -> String {
        let compat = raw.precomposedStringWithCompatibilityMapping
        let stripped = String(String.UnicodeScalarView(compat.unicodeScalars.filter { !invisibleScalars.contains($0.value) }))
        let folded = stripped.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        let mapped = String(String.UnicodeScalarView(folded.unicodeScalars.map { homoglyphs[$0] ?? $0 }))
        return mapped
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Words and phrases that mean a click, key or menu item commits something: sends, deletes, pays, grants,
/// quits or otherwise cannot be easily undone. English plus common localized equivalents. Matched against
/// folded labels only, anywhere in the label, at a word start (so "Deleted" and "Sending" also match).
public enum RiskLexicon {

    static let englishVerbs: [String] = [
        "send", "submit", "post", "publish", "pay", "buy", "purchase", "order", "checkout", "place order",
        "delete", "remove", "erase", "empty trash", "move to trash", "trash", "transfer", "confirm", "sign",
        "sign in", "log in", "login", "log out", "logout", "install", "uninstall", "allow", "share", "quit",
        "shut down", "restart", "reset", "unsubscribe", "discard", "overwrite", "replace", "reply", "forward",
        "approve", "accept", "grant", "authorize", "ok", "continue", "agree", "upload", "save password"
    ]

    static let germanVerbs: [String] = [
        "senden", "absenden", "bezahlen", "zahlen", "kaufen", "bestellen", "löschen", "entfernen", "papierkorb",
        "überweisen", "bestätigen", "unterschreiben", "anmelden", "abmelden", "installieren", "erlauben",
        "teilen", "beenden", "neustarten", "zurücksetzen", "abbestellen", "verwerfen", "überschreiben",
        "ersetzen", "antworten", "weiterleiten", "genehmigen", "akzeptieren", "zustimmen", "weiter",
        "hochladen", "fortfahren", "deinstallieren", "veröffentlichen", "freigeben"
    ]

    static let frenchVerbs: [String] = [
        "envoyer", "soumettre", "publier", "payer", "acheter", "commander", "supprimer", "effacer", "retirer",
        "corbeille", "transférer", "confirmer", "signer", "installer", "autoriser", "partager", "quitter",
        "redémarrer", "réinitialiser", "désinstaller", "désabonner", "rejeter", "écraser", "remplacer",
        "répondre", "transmettre", "approuver", "accepter", "accorder", "continuer", "d'accord",
        "se connecter", "se déconnecter", "télécharger", "téléverser", "enregistrer le mot de passe"
    ]

    static let spanishVerbs: [String] = [
        "enviar", "publicar", "pagar", "comprar", "pedir", "eliminar", "borrar", "quitar", "papelera",
        "transferir", "confirmar", "firmar", "instalar", "permitir", "compartir", "salir", "cerrar sesión",
        "reiniciar", "restablecer", "desinstalar", "darse de baja", "descartar", "sobrescribir", "reemplazar",
        "responder", "reenviar", "aprobar", "aceptar", "conceder", "autorizar", "continuar", "de acuerdo",
        "iniciar sesión", "subir", "cargar", "guardar contraseña"
    ]

    static let italianVerbs: [String] = [
        "inviare", "invia", "pubblica", "pagare", "acquistare", "ordina", "elimina", "cancella", "rimuovi",
        "cestino", "trasferire", "conferma", "firma", "installa", "consenti", "condividi", "esci", "riavvia",
        "ripristina", "disinstalla", "annulla iscrizione", "scarta", "sovrascrivi", "sostituisci", "rispondi",
        "inoltra", "approva", "accetta", "concedi", "autorizza", "continua", "d'accordo", "accedi", "carica"
    ]

    static let portugueseVerbs: [String] = [
        "enviar", "publicar", "pagar", "comprar", "pedir", "excluir", "apagar", "remover", "lixeira",
        "transferir", "confirmar", "assinar", "instalar", "permitir", "compartilhar", "sair", "reiniciar",
        "redefinir", "desinstalar", "cancelar inscrição", "descartar", "substituir", "responder", "encaminhar",
        "aprovar", "aceitar", "conceder", "autorizar", "continuar", "concordar", "entrar", "fazer login",
        "carregar", "salvar senha"
    ]

    static let hindiVerbs: [String] = [
        "भेजें", "भेजो", "भुगतान", "खरीदें", "हटाएं", "हटाएँ", "मिटाएं", "मिटाएँ", "पुष्टि करें", "साइन इन",
        "स्वीकार करें", "जारी रखें", "इंस्टॉल करें", "साझा करें", "प्रकाशित करें", "अपलोड करें",
        "बंद करें", "रीसेट", "अनुमति दें", "ऑर्डर करें"
    ]

    static let russianVerbs: [String] = [
        "отправить", "удалить", "оплатить", "купить", "подтвердить", "опубликовать", "установить", "разрешить"
    ]

    /// Every destructive keyword, folded the same way as labels.
    public static let keywords: [String] = (englishVerbs + germanVerbs + frenchVerbs + spanishVerbs
        + italianVerbs + portugueseVerbs + hindiVerbs + russianVerbs).map(LabelFolding.fold)

    /// Pattern over folded text. The leading boundary keeps "ok" out of "book"; the match may sit anywhere.
    public static let destructivePattern: String =
        #"(?<![\p{L}\p{N}\p{M}])(?:"# + keywords.map { NSRegularExpression.escapedPattern(for: $0) }
        .sorted { $0.count > $1.count }
        .joined(separator: "|") + ")"

    static let destructiveRegex: NSRegularExpression? = try? NSRegularExpression(pattern: destructivePattern)

    /// Credential, payment and identity fields (folded text).
    public static let credentialPattern =
        #"password|passcode|cvv|cvc|card number|credit card|security code|(?<![\p{L}\p{N}])pin(?![\p{L}\p{N}])|social security|mot de passe|contraseña|passwort|パスワード"#

    static let credentialRegex: NSRegularExpression? = try? NSRegularExpression(pattern: credentialPattern)

    public static func matchesDestructive(_ label: String) -> Bool {
        let folded = LabelFolding.fold(label)
        guard !folded.isEmpty, let regex = destructiveRegex else { return false }
        return regex.firstMatch(in: folded, range: NSRange(folded.startIndex..., in: folded)) != nil
    }

    public static func matchesCredential(_ label: String) -> Bool {
        let folded = LabelFolding.fold(label)
        guard !folded.isEmpty, let regex = credentialRegex else { return false }
        return regex.firstMatch(in: folded, range: NSRange(folded.startIndex..., in: folded)) != nil
    }
}
