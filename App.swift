import SwiftUI
import AppKit
import UniformTypeIdentifiers

let paperW: CGFloat = 1181
let paperH: CGFloat = 1748
let profileLink = "https://files.farbenwerk.com/dl/icc-dl-fw/ICC-Profile165-CP1500c.icc"

struct Photo: Identifiable {
    let id = UUID()
    var name: String
    var source: URL
    var screen: NSImage
    var width: CGFloat
    var height: CGFloat
    var fill = true
    var x: CGFloat = 0.5
    var y: CGFloat = 0.5
    var turns = 0
    var margin = 0
    var copies = 1
}

struct Placement {
    var sheetW: CGFloat
    var sheetH: CGFloat
    var m: CGFloat
    var areaW: CGFloat
    var areaH: CGFloat
    var w: CGFloat
    var h: CGFloat
    var x: CGFloat
    var y: CGFloat
}

// Même calcul que le moteur d'impression (selphy_raster.c, sheet).
func place(_ p: Photo) -> Placement {
    let odd = p.turns % 2 == 1
    let w: CGFloat = odd ? p.height : p.width
    let h: CGFloat = odd ? p.width : p.height
    let land = w > h
    let sheetW: CGFloat = land ? paperH : paperW
    let sheetH: CGFloat = land ? paperW : paperH
    let m = CGFloat(p.margin)
    let areaW: CGFloat = sheetW - 2 * m
    let areaH: CGFloat = sheetH - 2 * m
    let rx: CGFloat = areaW / w
    let ry: CGFloat = areaH / h
    let s: CGFloat = p.fill ? max(rx, ry) : min(rx, ry)
    var pw: CGFloat = (w * s).rounded()
    var ph: CGFloat = (h * s).rounded()
    if p.fill {
        pw = max(pw, areaW)
        ph = max(ph, areaH)
    } else {
        pw = min(pw, areaW)
        ph = min(ph, areaH)
    }
    let x: CGFloat = m + (areaW - pw) * p.x
    let y: CGFloat = m + (areaH - ph) * p.y
    return Placement(sheetW: sheetW, sheetH: sheetH, m: m, areaW: areaW, areaH: areaH, w: pw, h: ph, x: x, y: y)
}

func shell(_ path: String, _ arguments: [String]) -> (ok: Bool, text: String) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = arguments
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = pipe
    do { try task.run() } catch { return (false, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return (task.terminationStatus == 0, String(decoding: data, as: UTF8.self))
}

func tell(_ text: String) {
    let alert = NSAlert()
    alert.messageText = text
    alert.runModal()
}

func loadImage(_ url: URL) -> NSImage? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return NSImage(data: data)
}

final class Store: ObservableObject {
    @Published var photos: [Photo] = []
    @Published var selection: UUID? { didSet { updateProof() } }
    @Published var showProof = false { didSet { updateProof() } }
    @Published var correct = true { didSet { updateProof() } }
    @Published var intent = 0 { didSet { updateProof() } }
    @Published var proofs: [String: NSImage] = [:]
    @Published var printer: String? = nil
    @Published var paper: String? = nil
    @Published var hasProfile = false
    @Published var busy: String? = nil
    @Published var dropping = false

    private var profileVersion = 0
    private var requested = Set<String>()
    private var started = false
    private var timer: Timer?
    private let jobs = DispatchQueue(label: "selphy.jobs")
    private let engine = Bundle.main.path(forResource: "selphy-raster", ofType: nil) ?? ""
    private let work = FileManager.default.temporaryDirectory.appendingPathComponent("selphy-" + UUID().uuidString)
    private let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SELPHY Monterey")

    private var profile: URL { support.appendingPathComponent("profil.icc") }

    var current: Photo? { photos.first { $0.id == selection } }

    func start() {
        if started { return }
        started = true
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        hasProfile = findProfile()
        refreshPrinter()
        timer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in self?.refreshPrinter() }
        if !hasProfile {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.askProfile() }
        }
    }

    func edit(_ change: (inout Photo) -> Void) {
        guard let i = photos.firstIndex(where: { $0.id == selection }) else { return }
        change(&photos[i])
    }

    func remove(_ id: UUID) {
        photos.removeAll { $0.id == id }
        if selection == id { selection = photos.last?.id }
    }

    func applyToAll() {
        guard let model = current else { return }
        for i in photos.indices {
            photos[i].fill = model.fill
            photos[i].margin = model.margin
        }
    }

    // MARK: photos

    func choosePhotos() {
        let panel = NSOpenPanel()
        panel.message = "Photos à imprimer"
        panel.allowedContentTypes = [UTType.image]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func drop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let file = url else { return }
                DispatchQueue.main.async { self.add([file]) }
            }
        }
        return true
    }

    func add(_ urls: [URL]) {
        busy = "Ajout des photos…"
        jobs.async {
            var errors: [String] = []
            for url in urls {
                let result = self.read(url)
                DispatchQueue.main.async {
                    if let photo = result.photo {
                        self.photos.append(photo)
                        self.selection = photo.id
                    }
                }
                if let error = result.error { errors.append(url.lastPathComponent + " : " + error) }
            }
            let report = errors.joined(separator: "\n")
            DispatchQueue.main.async {
                self.busy = nil
                if !report.isEmpty { tell(report) }
            }
        }
    }

    private func read(_ url: URL) -> (photo: Photo?, error: String?) {
        let folder = work.appendingPathComponent(UUID().uuidString)
        let ext = url.pathExtension.lowercased()
        var source = folder.appendingPathComponent("source." + ext)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if ext == "tif" || ext == "tiff" {
                source = folder.appendingPathComponent("source.png")
                _ = shell("/usr/bin/sips", ["-s", "format", "png", url.path, "--out", source.path])
            } else if ext != "jpg" && ext != "jpeg" && ext != "png" {
                source = folder.appendingPathComponent("source.jpg")
                _ = shell("/usr/bin/sips", ["-s", "format", "jpeg", "-s", "formatOptions", "best", url.path, "--out", source.path])
            } else {
                try FileManager.default.copyItem(at: url, to: source)
            }
        } catch {
            return (nil, error.localizedDescription)
        }
        let screen = folder.appendingPathComponent("screen.jpg")
        let unused = folder.appendingPathComponent("none.jpg")
        let result = shell(engine, ["view", source.path, "-", screen.path, unused.path, "0", "0"])
        let numbers = result.text.split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
        guard result.ok, numbers.count >= 2, let image = loadImage(screen) else {
            return (nil, result.text.isEmpty ? "image illisible" : result.text)
        }
        let photo = Photo(name: url.lastPathComponent, source: source, screen: image,
                          width: CGFloat(numbers[numbers.count - 2]), height: CGFloat(numbers[numbers.count - 1]))
        return (photo, nil)
    }

    // MARK: aperçu

    private func proofKey(_ id: UUID) -> String {
        "\(id.uuidString)-\(intent)-\(correct)-\(profileVersion)"
    }

    func image(for photo: Photo) -> NSImage? {
        showProof ? proofs[proofKey(photo.id)] : photo.screen
    }

    func updateProof() {
        guard showProof, hasProfile, let photo = current else { return }
        let key = proofKey(photo.id)
        if requested.contains(key) { return }
        requested.insert(key)
        let folder = photo.source.deletingLastPathComponent()
        let screen = folder.appendingPathComponent("screen-proof.jpg")
        let proof = folder.appendingPathComponent(key + ".jpg")
        let arguments = ["view", photo.source.path, profile.path, screen.path, proof.path, String(intent), correct ? "1" : "0"]
        jobs.async {
            _ = shell(self.engine, arguments)
            let image = loadImage(proof)
            DispatchQueue.main.async {
                if let found = image { self.proofs[key] = found }
            }
        }
    }

    // MARK: profil couleur

    @discardableResult
    private func install(_ data: Data) -> Bool {
        guard data.count > 128, String(decoding: data.subdata(in: 36..<40), as: UTF8.self) == "acsp" else { return false }
        do { try data.write(to: profile, options: .atomic) } catch { return false }
        profileVersion += 1
        hasProfile = true
        updateProof()
        return true
    }

    private func findProfile() -> Bool {
        if FileManager.default.fileExists(atPath: profile.path) { return true }
        let home = FileManager.default.homeDirectoryForCurrentUser
        for place in ["Downloads", "Library/ColorSync/Profiles", "Desktop"] {
            let folder = home.appendingPathComponent(place)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names.sorted() where name.range(of: "CP1500.*\\.ic[cm]$", options: [.regularExpression, .caseInsensitive]) != nil {
                if let data = try? Data(contentsOf: folder.appendingPathComponent(name)), install(data) { return true }
            }
        }
        return false
    }

    func askProfile() {
        let alert = NSAlert()
        alert.messageText = "Profil couleur de la CP1500"
        alert.informativeText = "Il corrige les couleurs à l’impression. Le profil Farbenwerk est gratuit pour un usage personnel."
        alert.addButton(withTitle: "Télécharger")
        alert.addButton(withTitle: "Choisir un fichier…")
        alert.addButton(withTitle: "Plus tard")
        let answer = alert.runModal()
        if answer == .alertFirstButtonReturn { downloadProfile() }
        if answer == .alertSecondButtonReturn { chooseProfile() }
    }

    func downloadProfile() {
        guard let url = URL(string: profileLink) else { return }
        busy = "Téléchargement du profil…"
        URLSession.shared.dataTask(with: url) { data, _, _ in
            DispatchQueue.main.async {
                self.busy = nil
                if let found = data, self.install(found) { return }
                tell("Le téléchargement a échoué. Vérifie la connexion, ou choisis le fichier à la main.")
            }
        }.resume()
    }

    func chooseProfile() {
        let panel = NSOpenPanel()
        panel.message = "Choisis le profil ICC-Profile165-CP1500c.icc"
        if panel.runModal() == .OK, let url = panel.url {
            if let data = try? Data(contentsOf: url), install(data) { return }
            tell("Ce fichier n’est pas un profil ICC.")
        }
    }

    // MARK: imprimante

    func refreshPrinter() {
        DispatchQueue.global().async {
            let list = shell("/usr/bin/lpstat", ["-e"])
            var queue: String? = nil
            var paper: String? = nil
            if list.ok {
                queue = list.text.split(whereSeparator: { $0.isNewline }).map { String($0) }
                    .first { $0.lowercased().contains("selphy") || $0.lowercased().contains("cp1500") }
            }
            if let name = queue {
                let options = shell("/usr/bin/lpoptions", ["-p", name, "-l"]).text
                for line in options.split(whereSeparator: { $0.isNewline }).map({ String($0) }) where line.hasPrefix("PageSize") {
                    if let found = line.range(of: "Postcard[.-]Fullbleed", options: .regularExpression) {
                        paper = String(line[found])
                    }
                }
            }
            let foundQueue = queue
            let foundPaper = paper
            DispatchQueue.main.async {
                self.printer = foundQueue
                self.paper = foundPaper
            }
        }
    }

    func send(all: Bool) {
        let list: [Photo] = all ? photos : photos.filter { $0.id == selection }
        if list.isEmpty { return }
        guard let queue = printer else {
            tell("Aucune SELPHY trouvée. Ajoute-la dans Préférences Système > Imprimantes et scanners.")
            return
        }
        guard let size = paper else {
            tell("L’imprimante ne propose pas le papier Postcard sans bords.")
            return
        }
        if correct && !hasProfile {
            askProfile()
            return
        }
        let total = list.reduce(0) { $0 + $1.copies }
        let alert = NSAlert()
        alert.messageText = total > 1 ? "Imprimer \(total) tirages ?" : "Imprimer 1 tirage ?"
        alert.informativeText = "Sur l’imprimante, désactive « Image Optimize »."
        alert.addButton(withTitle: "Imprimer")
        alert.addButton(withTitle: "Annuler")
        if alert.runModal() != .alertFirstButtonReturn { return }

        let useProfile = correct
        let profilePath = useProfile ? profile.path : "-"
        let rendering = String(intent)
        busy = "Préparation et envoi à l’imprimante…"
        jobs.async {
            var sent = 0
            var failure: String? = nil
            for photo in list {
                let out = photo.source.deletingLastPathComponent().appendingPathComponent("impression.jpg")
                let prepared = shell(self.engine, ["print", photo.source.path, profilePath, out.path,
                                                   photo.fill ? "fill" : "fit",
                                                   String(Double(photo.x)), String(Double(photo.y)),
                                                   String(photo.turns), String(photo.margin),
                                                   rendering, useProfile ? "1" : "0"])
                if !prepared.ok {
                    failure = prepared.text
                    break
                }
                let printed = shell("/usr/bin/lp", ["-d", queue, "-n", String(photo.copies), "-t", "SELPHY \(sent + 1)",
                                                    "-o", "PageSize=\(size)", "-o", "MediaType=photographic",
                                                    "-o", "print-scaling=fill", out.path])
                if !printed.ok {
                    failure = printed.text
                    break
                }
                sent += 1
            }
            let count = sent
            let problem = failure
            DispatchQueue.main.async {
                self.busy = nil
                if let message = problem {
                    tell("Envoi impossible : \(message)\nPhotos déjà envoyées : \(count).")
                } else {
                    tell(count > 1 ? "\(count) photos envoyées à l’imprimante." : "Photo envoyée à l’imprimante.")
                }
            }
        }
    }
}

struct PhotoList: View {
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Photos").bold()
                Spacer()
                Button("Ajouter…") { store.choosePhotos() }
            }
            .padding(10)
            Divider()
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(store.photos) { photo in row(photo) }
                }
                .padding(6)
            }
        }
    }

    private func row(_ photo: Photo) -> some View {
        let selected = store.selection == photo.id
        return HStack {
            Image(nsImage: photo.screen)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 48, height: 48)
            VStack(alignment: .leading) {
                Text(photo.name).lineLimit(1).truncationMode(.middle)
                Text(photo.copies > 1 ? "\(photo.copies) exemplaires" : "1 exemplaire").font(.caption).opacity(0.7)
            }
            Spacer()
            Button(action: { store.remove(photo.id) }) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .opacity(0.6)
        }
        .padding(6)
        .foregroundColor(selected ? Color.white : Color.primary)
        .background(selected ? Color.accentColor : Color.clear)
        .cornerRadius(7)
        .contentShape(Rectangle())
        .onTapGesture { store.selection = photo.id }
    }
}

struct SheetPreview: View {
    @EnvironmentObject var store: Store
    let photo: Photo
    @State private var origin: CGPoint? = nil

    var body: some View {
        GeometryReader { area in
            page(area.size)
        }
    }

    private func page(_ size: CGSize) -> some View {
        let l = place(photo)
        let byWidth: CGFloat = (size.width - 60) / l.sheetW
        let byHeight: CGFloat = (size.height - 60) / l.sheetH
        let k: CGFloat = max(0.01, min(byWidth, byHeight))
        return ZStack {
            Color.white
            picture(l, k)
        }
        .frame(width: l.sheetW * k, height: l.sheetH * k)
        .shadow(radius: 8)
        .gesture(drag(l, k))
        .position(x: size.width / 2, y: size.height / 2)
    }

    @ViewBuilder
    private func picture(_ l: Placement, _ k: CGFloat) -> some View {
        if let image = store.image(for: photo) {
            turned(image, l, k)
        } else {
            Text(store.hasProfile ? "Calcul de l’aperçu…" : "Profil couleur manquant")
                .foregroundColor(.black)
        }
    }

    private func turned(_ image: NSImage, _ l: Placement, _ k: CGFloat) -> some View {
        let odd = photo.turns % 2 == 1
        let width: CGFloat = (odd ? l.h : l.w) * k
        let height: CGFloat = (odd ? l.w : l.h) * k
        let cx: CGFloat = (l.x - l.m + l.w / 2) * k
        let cy: CGFloat = (l.y - l.m + l.h / 2) * k
        return ZStack {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: width, height: height)
                .rotationEffect(Angle(degrees: Double(photo.turns) * 90))
                .position(x: cx, y: cy)
        }
        .frame(width: l.areaW * k, height: l.areaH * k)
        .clipped()
    }

    private func drag(_ l: Placement, _ k: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                if !photo.fill { return }
                let from = origin ?? CGPoint(x: photo.x, y: photo.y)
                if origin == nil { origin = from }
                let roomX: CGFloat = l.areaW - l.w
                let roomY: CGFloat = l.areaH - l.h
                store.edit { p in
                    if roomX < -0.5 { p.x = min(1, max(0, from.x + value.translation.width / k / roomX)) }
                    if roomY < -0.5 { p.y = min(1, max(0, from.y + value.translation.height / k / roomY)) }
                }
            }
            .onEnded { _ in origin = nil }
    }
}

struct Stage: View {
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(spacing: 0) {
            Picker("Aperçu", selection: $store.showProof) {
                Text("Photo").tag(false)
                Text("Rendu estimé").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)
            .padding(8)
            Divider()
            ZStack {
                Color(white: 0.6)
                if let photo = store.current {
                    SheetPreview(photo: photo)
                } else {
                    Text("Glisse des photos ici ou clique sur « Ajouter… »").foregroundColor(.white)
                }
                if store.dropping {
                    Rectangle().strokeBorder(Color.accentColor, lineWidth: 4)
                }
            }
            .clipped()
        }
    }
}

struct OptionsPanel: View {
    @EnvironmentObject var store: Store

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                framing.disabled(store.current == nil)
                Divider()
                colors
            }
            .padding(14)
        }
    }

    private func binding<T>(_ key: WritableKeyPath<Photo, T>, _ fallback: T) -> Binding<T> {
        Binding<T>(
            get: { store.current?[keyPath: key] ?? fallback },
            set: { value in store.edit { $0[keyPath: key] = value } }
        )
    }

    private var framing: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Cadrage").font(.headline)
            Picker("Cadrage", selection: binding(\Photo.fill, true)) {
                Text("Remplir").tag(true)
                Text("Photo entière").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Button("Pivoter d’un quart de tour") {
                store.edit { p in
                    p.turns = (p.turns + 1) % 4
                    p.x = 0.5
                    p.y = 0.5
                }
            }
            Button("Recentrer") {
                store.edit { p in
                    p.x = 0.5
                    p.y = 0.5
                }
            }
            Text("Marge blanche").font(.headline)
            Picker("Marge", selection: binding(\Photo.margin, 0)) {
                Text("Sans").tag(0)
                Text("3 mm").tag(35)
                Text("6 mm").tag(71)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Stepper("Exemplaires : \(store.current?.copies ?? 1)", value: binding(\Photo.copies, 1), in: 1...49)
            Button("Appliquer cadrage et marge à toutes") { store.applyToAll() }
        }
    }

    private var colors: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Couleurs").font(.headline)
            Toggle("Corriger pour la CP1500", isOn: $store.correct)
            Picker("Rendu", selection: $store.intent) {
                Text("Perceptuel").tag(0)
                Text("Colorimétrie relative").tag(1)
                Text("Saturation").tag(2)
            }
            .disabled(!store.correct)
            Text(store.hasProfile ? "Profil couleur chargé." : "Profil couleur manquant.")
                .font(.caption)
            if !store.hasProfile {
                Button("Télécharger le profil") { store.downloadProfile() }
            }
            Button("Choisir le profil…") { store.chooseProfile() }
        }
    }
}

struct BottomBar: View {
    @EnvironmentObject var store: Store

    private var status: String {
        if let text = store.busy { return text }
        guard let name = store.printer else { return "Aucune SELPHY : ajoute-la dans Imprimantes et scanners" }
        if store.paper == nil { return name + " : papier Postcard sans bords introuvable" }
        return name + " prête à recevoir"
    }

    var body: some View {
        let ready = store.printer != nil && store.paper != nil
        let total = store.photos.reduce(0) { $0 + $1.copies }
        return HStack {
            Circle().fill(ready ? Color.green : Color.orange).frame(width: 9, height: 9)
            Text(status).lineLimit(1).foregroundColor(.secondary)
            Spacer()
            if store.busy != nil { ProgressView().controlSize(.small) }
            Button("Imprimer cette photo") { store.send(all: false) }
                .disabled(store.current == nil || store.busy != nil)
            Button(total > 1 ? "Imprimer tout (\(total))" : "Imprimer tout") { store.send(all: true) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("p")
                .disabled(store.photos.isEmpty || store.busy != nil)
        }
        .padding(12)
    }
}

struct ContentView: View {
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                PhotoList().frame(width: 220)
                Divider()
                Stage().frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                OptionsPanel().frame(width: 270)
            }
            Divider()
            BottomBar()
        }
        .frame(minWidth: 940, minHeight: 620)
        .onDrop(of: [UTType.fileURL], isTargeted: $store.dropping) { providers in store.drop(providers) }
        .onAppear { store.start() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct SelphyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = Store()

    var body: some Scene {
        WindowGroup("SELPHY Monterey") {
            ContentView().environmentObject(store)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Ajouter des photos…") { store.choosePhotos() }.keyboardShortcut("o")
            }
        }
    }
}
