import SwiftUI
import PhotosUI
import Vision
import UIKit
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Models

enum Platform: String, Codable, CaseIterable, Identifiable {
    case shopee = "Shopee"
    case tiktok = "TikTok Shop"
    case other = "Khác"

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .shopee: return Color(red: 0.93, green: 0.30, blue: 0.12)
        case .tiktok: return Color(red: 0.05, green: 0.05, blue: 0.08)
        case .other: return .gray
        }
    }

    static func detect(from link: String) -> Platform? {
        let value = link.lowercased()
        if value.contains("shopee.") || value.contains("s.shopee") { return .shopee }
        if value.contains("tiktok.") || value.contains("vt.tiktok") { return .tiktok }
        return nil
    }
}

struct ProductEntry: Identifiable, Codable, Hashable {
    var id = UUID()
    var platform: Platform = .shopee
    var title: String = ""
    var url: String = ""
    var price: Double = 0
    var shippingFee: Double = 0
    var voucher: Double = 0
    var soldCount: Int = 0
    var rating: Double = 0
    var reviewCount: Int = 0
    var shopName: String = ""
    var isMall: Bool = false
    var shopAgeMonths: Int = 0
    var shopRating: Double = 0
    var responseRate: Double = 0
    /// Mỗi đánh giá một dòng. Có thể ghi dạng: 5| Nội dung đánh giá
    var reviewsText: String = ""
    var createdAt = Date()
    // Optional để dữ liệu bản cũ vẫn đọc được.
    var category: String?
    var targetPrice: Double?
    var notes: String?
    /// Quy cách để so công bằng: ví dụ 2 cái, 500 ml, 1 kg.
    var quantity: Double?
    var unitName: String?
    var lastCheckedAt: Date?
    var priceSource: String?

    var groupKey: String {
        let raw = (category?.trimmingCharacters(in: .whitespaces).isEmpty == false ? category! : title)
        return raw.folding(options: [.diacriticInsensitive, .caseInsensitive],
                           locale: Locale(identifier: "vi_VN")).lowercased()
    }

    var finalPrice: Double { max(price + shippingFee - voucher, 0) }

    /// Giá dùng để so sánh: ưu tiên giá trên mỗi đơn vị nếu đã nhập quy cách.
    var comparablePrice: Double {
        if let quantity, quantity > 0 {
            return finalPrice / quantity
        }
        return finalPrice
    }

    var unitLabel: String {
        let unit = unitName?.trimmingCharacters(in: .whitespaces)
        return (unit?.isEmpty == false) ? unit! : "sản phẩm"
    }
}

struct ReviewVerdict: Identifiable {
    let id = UUID()
    let text: String
    let label: String
    let isSuspicious: Bool
}

struct ScoreBreakdown {
    let overall: Double
    let trust: Double
    let priceValue: Double
    let ratingScore: Double
    let soldScore: Double
    let reviewScore: Double
    let shopScore: Double
    let flags: [String]
    let verdicts: [ReviewVerdict]
    let reviewSampleCount: Int
    let suspiciousReviewCount: Int
    let repeatedComplaints: [String]

    var recommendation: String {
        if overall >= 80 { return "Đáng mua" }
        if overall >= 65 { return "Cân nhắc được" }
        if overall >= 50 { return "Cần soi kỹ" }
        return "Rủi ro cao"
    }
}

// MARK: - Scoring engine

enum ScoreEngine {
    static func analyze(_ entry: ProductEntry, cheapestPrice: Double) -> ScoreBreakdown {
        let review = analyzeReviews(entry.reviewsText)

        let confidence = min(1, log10(Double(entry.reviewCount) + 1) / 3)
        let rawRating = entry.rating > 0 ? min(entry.rating, 5) / 5 * 100 : 50
        let ratingScore = clamp(50 + (rawRating - 50) * confidence)

        let soldScore = clamp(log10(Double(entry.soldCount) + 1) / 5 * 100)

        var shopScore = 35.0
        if entry.isMall { shopScore += 25 }
        shopScore += min(Double(entry.shopAgeMonths), 24) / 24 * 15
        shopScore += min(max(entry.responseRate, 0), 100) / 100 * 10
        if entry.shopRating > 4 { shopScore += min((entry.shopRating - 4) * 15, 15) }
        shopScore = clamp(shopScore)

        let trust = clamp(ratingScore * 0.20 + soldScore * 0.15 + review.score * 0.40 + shopScore * 0.25)
        let priceValue = entry.comparablePrice > 0 && cheapestPrice > 0
            ? clamp(cheapestPrice / entry.comparablePrice * 100)
            : 0
        let overall = clamp(trust * 0.70 + priceValue * 0.30)

        var flags = review.flags
        if entry.soldCount >= 1000 && entry.reviewCount > 0 &&
            Double(entry.reviewCount) / Double(entry.soldCount) < 0.005 {
            flags.append("Lượt bán rất cao nhưng số đánh giá quá ít, cần kiểm tra đơn ảo.")
        }
        if entry.rating >= 4.9 && review.suspiciousRatio >= 0.3 {
            flags.append("Sao gần tuyệt đối nhưng nhiều đánh giá có dấu hiệu seeding/đổi quà.")
        }
        if !entry.isMall && entry.shopAgeMonths > 0 && entry.shopAgeMonths < 3 {
            flags.append("Shop mới mở dưới 3 tháng và không phải Mall/Official.")
        }
        if entry.comparablePrice > 0 && cheapestPrice > 0 && entry.comparablePrice > cheapestPrice * 1.25 {
            flags.append("Giá quy đổi cao hơn nơi rẻ nhất trong nhóm trên 25%.")
        }
        if entry.reviewsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            flags.append("Chưa dán mẫu đánh giá nên điểm review chỉ là điểm trung tính.")
        }

        return ScoreBreakdown(
            overall: overall,
            trust: trust,
            priceValue: priceValue,
            ratingScore: ratingScore,
            soldScore: soldScore,
            reviewScore: review.score,
            shopScore: shopScore,
            flags: flags,
            verdicts: review.verdicts,
            reviewSampleCount: review.verdicts.count,
            suspiciousReviewCount: review.verdicts.filter(\.isSuspicious).count,
            repeatedComplaints: review.repeatedComplaints
        )
    }

    private static func analyzeReviews(_ text: String)
        -> (score: Double, suspiciousRatio: Double, flags: [String], verdicts: [ReviewVerdict], repeatedComplaints: [String]) {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return (50, 0, [], [], []) }

        var seen = Set<String>()
        var previousTokenSets: [Set<String>] = []
        var verdicts: [ReviewVerdict] = []
        var suspiciousCount = 0
        var duplicateCount = 0
        var specificCount = 0
        var complaintCounts: [String: Int] = [:]

        let giftKeywords = ["tang qua", "doi qua", "hoan tien", "nhan xu", "lay xu", "cho 5 sao", "5 sao nha"]
        let genericKeywords = ["ung ho shop dai dai", "san pham tuyet voi", "chat luong vuot mong doi", "hang dep giao nhanh"]
        let unusedKeywords = ["chua dung", "chua su dung", "chua test", "moi nhan chua"]
        let detailKeywords = ["size", "kich thuoc", "mau", "vai", "chat lieu", "pin", "mui", "can nang", "cm", "kg", "ml", "dung duoc", "bi loi", "hong", "rach", "khac hinh"]
        let negativeKeywords = ["hong", "loi", "rach", "khac hinh", "mong", "chat", "rong", "yeu", "nong", "mui", "ngua", "kich ung", "gia", "khong giong", "that vong", "kem"]
        let complaintCategories: [(String, [String])] = [
            ("Pin/yếu, nóng hoặc nhanh hết", ["pin yeu", "het pin", "pin nhanh", "nong may", "phong pin"]),
            ("Hỏng/lỗi khi dùng", ["hong", "bi loi", "khong len nguon", "liet", "de vo"]),
            ("Khác hình/khác mô tả", ["khac hinh", "khong giong hinh", "khac mo ta", "sai mau"]),
            ("Chất liệu mỏng/kém", ["vai mong", "chat lieu kem", "mong lam", "op ep"]),
            ("Sai size/form", ["chat", "rong", "sai size", "khong vua"]),
            ("Mùi/kích ứng", ["mui hac", "ngua", "kich ung", "noi man"]),
            ("Nghi hàng giả", ["hang gia", "fake", "khong phai chinh hang"]),
            ("Giao hàng/đóng gói", ["giao cham", "hop mop", "dong goi kem", "thieu hang"])
        ]

        for rawLine in lines {
            let parsed = parseStarPrefix(rawLine)
            let content = parsed.content
            let normalized = normalize(content)
            var reasons: [String] = []

            if seen.contains(normalized) {
                reasons.append("Trùng lặp")
                duplicateCount += 1
            } else {
                let tokens = Set(normalized.split(separator: " ").map(String.init))
                let nearDuplicate = previousTokenSets.contains { old in
                    let union = tokens.union(old).count
                    return union > 0 && Double(tokens.intersection(old).count) / Double(union) >= 0.82
                }
                if nearDuplicate {
                    reasons.append("Gần trùng với review khác")
                    duplicateCount += 1
                }
                previousTokenSets.append(tokens)
            }
            seen.insert(normalized)

            if giftKeywords.contains(where: { normalized.contains($0) }) {
                reasons.append("Có dấu hiệu đổi quà/lấy xu")
            }
            if genericKeywords.contains(where: { normalized.contains($0) }) {
                reasons.append("Văn mẫu chung chung")
            }
            if unusedKeywords.contains(where: { normalized.contains($0) }) {
                reasons.append("Chưa dùng đã đánh giá")
            }
            if content.count < 18 {
                reasons.append("Quá ngắn, thiếu trải nghiệm thật")
            }
            if repeatedWordRatio(normalized) > 0.45 && normalized.split(separator: " ").count >= 6 {
                reasons.append("Lặp chữ để đủ độ dài")
            }
            if let star = parsed.star, star >= 4,
               negativeKeywords.contains(where: { normalized.contains($0) }) {
                reasons.append("Sao cao nhưng nội dung đang chê")
            }

            for (name, keywords) in complaintCategories
            where keywords.contains(where: { normalized.contains($0) }) {
                complaintCounts[name, default: 0] += 1
            }

            let isSpecific = content.count >= 45 ||
                content.rangeOfCharacter(from: .decimalDigits) != nil ||
                detailKeywords.contains(where: { normalized.contains($0) })
            if isSpecific && reasons.isEmpty { specificCount += 1 }

            let suspicious = !reasons.isEmpty
            if suspicious { suspiciousCount += 1 }
            let starPrefix = parsed.star.map { "\(Int($0)) sao • " } ?? ""
            verdicts.append(ReviewVerdict(
                text: content,
                label: starPrefix + (suspicious ? reasons.joined(separator: ", ") : (isSpecific ? "Có chi tiết trải nghiệm" : "Bình thường")),
                isSuspicious: suspicious
            ))
        }

        let suspiciousRatio = Double(suspiciousCount) / Double(lines.count)
        let specificRatio = Double(specificCount) / Double(lines.count)
        let repeatedComplaints = complaintCounts
            .filter { $0.value >= 2 }
            .sorted { $0.value > $1.value }
            .map { "\($0.key): \($0.value) người cùng nhắc" }
        let complaintPenalty = min(Double(repeatedComplaints.count) * 4, 12)
        let score = clamp(88 - suspiciousRatio * 72 + specificRatio * 12 - complaintPenalty)

        var flags: [String] = []
        if suspiciousCount > 0 {
            flags.append("\(suspiciousCount)/\(lines.count) đánh giá mẫu bị gắn cờ.")
        }
        if duplicateCount > 0 {
            flags.append("Có \(duplicateCount) đánh giá trùng hoặc gần trùng.")
        }
        if !repeatedComplaints.isEmpty {
            flags.append("Lỗi lặp cần chú ý: " + repeatedComplaints.joined(separator: "; ") + ".")
        }
        if specificRatio >= 0.4 {
            flags.append("Nhiều đánh giá có chi tiết cụ thể, tín hiệu tốt.")
        }
        return (score, suspiciousRatio, flags, verdicts, repeatedComplaints)
    }

    private static func parseStarPrefix(_ line: String) -> (star: Double?, content: String) {
        let parts = line.split(separator: "|", maxSplits: 1)
        if parts.count == 2,
           let star = Double(parts[0].trimmingCharacters(in: .whitespaces)) {
            return (star, String(parts[1]).trimmingCharacters(in: .whitespaces))
        }
        return (nil, line)
    }

    private static func stripStarPrefix(_ line: String) -> String {
        let parts = line.split(separator: "|", maxSplits: 1)
        if parts.count == 2, Double(parts[0].trimmingCharacters(in: .whitespaces)) != nil {
            return String(parts[1]).trimmingCharacters(in: .whitespaces)
        }
        return line
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "vi_VN"))
            .lowercased()
    }

    private static func repeatedWordRatio(_ text: String) -> Double {
        let words = text.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return 0 }
        let counts = Dictionary(grouping: words, by: { $0 }).values.map(\.count)
        return Double(counts.max() ?? 0) / Double(words.count)
    }

    private static func clamp(_ value: Double) -> Double {
        min(max(value, 0), 100)
    }
}

struct PriceSnapshot: Identifiable, Codable, Hashable {
    var id = UUID()
    var date = Date()
    var finalPrice: Double
}

// MARK: - Store

final class ProductStore: ObservableObject {
    @Published var entries: [ProductEntry] = [] {
        didSet { save() }
    }
    @Published var histories: [String: [PriceSnapshot]] = [:] {
        didSet { saveHistories() }
    }
    @Published var isRefreshing = false
    @Published var lastRefreshAt: Date?
    @Published var refreshMessage: String?

    private let key = "soigia.entries.v1"
    private let historyKey = "soigia.histories.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([ProductEntry].self, from: data) {
            entries = decoded
        } else {
            entries = Self.samples
        }
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let decoded = try? JSONDecoder().decode([String: [PriceSnapshot]].self, from: data) {
            histories = decoded
        }
    }

    var cheapestPrice: Double {
        entries.map(\.finalPrice).filter { $0 > 0 }.min() ?? 0
    }

    /// Chỉ so giá với sản phẩm cùng nhóm, không so tai nghe với áo thun.
    func cheapestPrice(for entry: ProductEntry) -> Double {
        entries.filter { $0.groupKey == entry.groupKey }
            .map(\.comparablePrice).filter { $0 > 0 }.min() ?? entry.comparablePrice
    }

    func competitors(for entry: ProductEntry) -> [ProductEntry] {
        entries.filter { $0.groupKey == entry.groupKey }
            .sorted { $0.comparablePrice < $1.comparablePrice }
    }

    func history(for entry: ProductEntry) -> [PriceSnapshot] {
        histories[entry.id.uuidString] ?? []
    }

    func score(for entry: ProductEntry) -> ScoreBreakdown {
        ScoreEngine.analyze(entry, cheapestPrice: cheapestPrice(for: entry))
    }

    func upsert(_ entry: ProductEntry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            entries.insert(entry, at: 0)
        }
        recordHistory(for: entry)
    }

    @MainActor
    func refreshAll(backendURL: String) async {
        let trimmed = backendURL.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        await PriceNotifier.requestPermission()
        let result = await PriceRefreshService.refresh(entries: entries, backendURL: trimmed)
        entries = result.entries
        for entry in result.entries { recordHistory(for: entry) }
        lastRefreshAt = Date()
        refreshMessage = result.failedCount == 0
            ? "Đã cập nhật \(result.updatedCount) sản phẩm."
            : "Cập nhật được \(result.updatedCount), lỗi \(result.failedCount). Kiểm tra backend/nguồn dữ liệu."
    }

    @MainActor
    func syncWatches(backendURL: String, deviceID: String) async {
        let trimmed = backendURL.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let token = UserDefaults.standard.string(forKey: "soigia.deviceToken")
        var success = 0
        var failed = 0
        for entry in entries where entry.url.hasPrefix("http") {
            do {
                try await BackendClient.syncWatch(
                    entry: entry, backendURL: trimmed,
                    deviceID: deviceID, deviceToken: token
                )
                success += 1
            } catch {
                failed += 1
            }
        }
        refreshMessage = failed == 0
            ? "Đã đồng bộ \(success) sản phẩm lên backend theo dõi 24/7."
            : "Đồng bộ được \(success), lỗi \(failed)."
    }

    func previousPrice(for entry: ProductEntry) -> Double? {
        let list = history(for: entry)
        guard list.count >= 2 else { return nil }
        return list[list.count - 2].finalPrice
    }

    func delete(ids: [UUID]) {
        entries.removeAll { ids.contains($0.id) }
        for id in ids { histories.removeValue(forKey: id.uuidString) }
    }

    private func recordHistory(for entry: ProductEntry) {
        guard entry.finalPrice > 0 else { return }
        var list = histories[entry.id.uuidString] ?? []
        if list.last?.finalPrice != entry.finalPrice {
            list.append(PriceSnapshot(finalPrice: entry.finalPrice))
            histories[entry.id.uuidString] = Array(list.suffix(90))
        }
    }

    func exportURL() -> URL? {
        guard let data = try? JSONEncoder().encode(entries) else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoiGia-du-lieu.json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func importEntries(from url: URL) throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        let imported = try JSONDecoder().decode([ProductEntry].self, from: data)
        for entry in imported { upsert(entry) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private func saveHistories() {
        if let data = try? JSONEncoder().encode(histories) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }

    static var samples: [ProductEntry] {
        var result: [ProductEntry] = [
            ProductEntry(
                platform: .shopee,
                title: "Ví dụ: Tai nghe Bluetooth X (dữ liệu mẫu)",
                url: "https://shopee.vn",
                price: 299000, shippingFee: 0, voucher: 30000,
                soldCount: 12000, rating: 4.8, reviewCount: 3200,
                shopName: "Shop mẫu A", isMall: true, shopAgeMonths: 36,
                shopRating: 4.9, responseRate: 98,
                reviewsText: """
                5| Pin dùng khoảng 5 giờ, đeo 2 giờ không đau tai, hộp sạc hơi nhẹ.
                4| Âm bass ổn trong tầm giá, mic khi đi xe bị gió.
                5| Shop tặng quà nên cho 5 sao nha mọi người.
                """
            ),
            ProductEntry(
                platform: .tiktok,
                title: "Ví dụ: Tai nghe Bluetooth X (dữ liệu mẫu)",
                url: "https://www.tiktok.com",
                price: 249000, shippingFee: 25000, voucher: 0,
                soldCount: 45000, rating: 4.9, reviewCount: 900,
                shopName: "Shop mẫu B", isMall: false, shopAgeMonths: 2,
                shopRating: 4.7, responseRate: 80,
                reviewsText: """
                5| Hàng đẹp giao nhanh
                5| Hàng đẹp giao nhanh
                5| Chưa dùng nhưng chắc là tốt, đánh giá trước.
                5| Sản phẩm tuyệt vời, chất lượng vượt mong đợi, sẽ ủng hộ shop dài dài.
                """
            )
        ]
        for index in result.indices {
            result[index].category = "Tai nghe Bluetooth X"
            result[index].targetPrice = 259000
        }
        return result
    }
}


// MARK: - OCR ảnh chụp màn hình

enum ScreenshotOCR {
    static func recognizeText(in image: UIImage) async throws -> String {
        guard let cgImage = image.cgImage else { return "" }
        return try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let observations = request.results as? [VNRecognizedTextObservation] ?? []
                let text = observations
                    .compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: "\n")
                continuation.resume(returning: text)
            }
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["vi-VN", "en-US"]
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Điền các số nhận diện được vào bản nháp. Người dùng luôn kiểm tra lại trước khi lưu.
    static func apply(text: String, to entry: inout ProductEntry) {
        let normalized = text.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "vi_VN")
        ).lowercased()

        if normalized.contains("shopee") { entry.platform = .shopee }
        if normalized.contains("tiktok") { entry.platform = .tiktok }
        if normalized.contains("mall") || normalized.contains("official store") {
            entry.isMall = true
        }

        // Giá: số dạng 299.000đ / 299,000₫. Lấy giá xuất hiện đầu tiên ở vùng giá chính
        // bằng cách chọn giá trị phổ biến nhất trong các ứng viên hợp lệ.
        let prices = matches(in: normalized, pattern: #"([0-9]{1,3}(?:[.,][0-9]{3})+)\s*(?:đ|₫|vnd)?"#)
            .compactMap { parseGroupedNumber($0) }
            .filter { $0 >= 1000 }
        if let price = mostCommon(prices) {
            entry.price = price
        }

        if let sold = firstNumber(in: normalized,
                                  pattern: #"([0-9]+(?:[.,][0-9]+)?)\s*(k|nghin|tr|trieu)?\s*(?:da ban|luot ban|sold)"#) {
            entry.soldCount = Int(sold)
        }
        if let reviews = firstNumber(in: normalized,
                                     pattern: #"([0-9]+(?:[.,][0-9]+)?)\s*(k|nghin|tr|trieu)?\s*(?:danh gia|reviews?|nhan xet)"#) {
            entry.reviewCount = Int(reviews)
        }
        if let rating = firstDecimal(in: normalized,
                                     pattern: #"([0-5](?:[.,][0-9])?)\s*(?:sao|star|/5)"#),
           rating > 0, rating <= 5 {
            entry.rating = rating
        }
    }

    private static func matches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range])
        }
    }

    private static func firstNumber(in text: String, pattern: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 2,
              let valueRange = Range(match.range(at: 1), in: text) else { return nil }
        let raw = String(text[valueRange]).replacingOccurrences(of: ",", with: ".")
        guard var value = Double(raw) else { return nil }
        if let unitRange = Range(match.range(at: 2), in: text) {
            let unit = String(text[unitRange])
            if unit == "k" || unit == "nghin" { value *= 1000 }
            if unit == "tr" || unit == "trieu" { value *= 1_000_000 }
        }
        return value
    }

    private static func firstDecimal(in text: String, pattern: String) -> Double? {
        guard let raw = matches(in: text, pattern: pattern).first else { return nil }
        return Double(raw.replacingOccurrences(of: ",", with: "."))
    }

    private static func parseGroupedNumber(_ raw: String) -> Double? {
        Double(raw.replacingOccurrences(of: ".", with: "")
                  .replacingOccurrences(of: ",", with: ""))
    }

    private static func mostCommon(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let counts = Dictionary(grouping: values, by: { $0 }).mapValues(\.count)
        return counts.max { $0.value < $1.value }?.key
    }
}

// MARK: - Backend dữ liệu của riêng bạn

/// Backend của bạn giữ API key và trả dữ liệu đã chuẩn hóa.
/// App chỉ gửi link sản phẩm, không chứa khóa bí mật trong IPA.
struct RemoteProductData: Decodable {
    var title: String?
    var price: Double?
    var shippingFee: Double?
    var voucher: Double?
    var soldCount: Int?
    var rating: Double?
    var reviewCount: Int?
    var shopName: String?
    var isMall: Bool?
    var shopAgeMonths: Int?
    var shopRating: Double?
    var responseRate: Double?
    var reviews: [String]?
    var checkedAt: String?
    var source: String?
}

enum BackendClient {
    static func fetch(link: String, platform: Platform, backendURL: String) async throws -> RemoteProductData {
        guard let url = URL(string: backendURL), url.scheme == "https" else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "url": link,
            "platform": platform.rawValue
        ])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(RemoteProductData.self, from: data)
    }

    static func apply(_ remote: RemoteProductData, to entry: inout ProductEntry) {
        if let value = remote.title { entry.title = value }
        if let value = remote.price { entry.price = value }
        if let value = remote.shippingFee { entry.shippingFee = value }
        if let value = remote.voucher { entry.voucher = value }
        if let value = remote.soldCount { entry.soldCount = value }
        if let value = remote.rating { entry.rating = value }
        if let value = remote.reviewCount { entry.reviewCount = value }
        if let value = remote.shopName { entry.shopName = value }
        if let value = remote.isMall { entry.isMall = value }
        if let value = remote.shopAgeMonths { entry.shopAgeMonths = value }
        if let value = remote.shopRating { entry.shopRating = value }
        if let value = remote.responseRate { entry.responseRate = value }
        if let reviews = remote.reviews, !reviews.isEmpty {
            entry.reviewsText = reviews.joined(separator: "\n")
        }
        if let source = remote.source { entry.priceSource = source }
        if let checkedAt = remote.checkedAt,
           let date = ISO8601DateFormatter().date(from: checkedAt) {
            entry.lastCheckedAt = date
        } else {
            entry.lastCheckedAt = Date()
        }
    }

    /// Đồng bộ một sản phẩm lên backend để backend tự kiểm tra giá 24/7,
    /// kể cả khi app đã đóng. backendURL trong app trỏ tới endpoint /soi-gia.
    static func syncWatch(entry: ProductEntry, backendURL: String,
                          deviceID: String, deviceToken: String?) async throws {
        guard var components = URLComponents(string: backendURL),
              components.scheme == "https" else { throw URLError(.badURL) }
        components.path = "/watch"
        components.query = nil
        guard let url = components.url else { throw URLError(.badURL) }

        var payload: [String: Any] = [
            "deviceId": deviceID,
            "url": entry.url,
            "platform": entry.platform.rawValue
        ]
        if let target = entry.targetPrice { payload["targetPrice"] = target }
        if let deviceToken { payload["deviceToken"] = deviceToken }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }
}

// MARK: - Cập nhật giá & thông báo

enum PriceNotifier {
    static func requestPermission() async {
        _ = try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge])
    }

    static func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}

enum PriceRefreshService {
    struct Result {
        var entries: [ProductEntry]
        var updatedCount: Int
        var failedCount: Int
    }

    static func refresh(entries: [ProductEntry], backendURL: String) async -> Result {
        var updated = entries
        var updatedCount = 0
        var failedCount = 0

        for index in updated.indices {
            let entry = updated[index]
            guard entry.url.hasPrefix("http") else { continue }
            do {
                let remote = try await BackendClient.fetch(
                    link: entry.url,
                    platform: entry.platform,
                    backendURL: backendURL
                )
                let oldPrice = entry.finalPrice
                BackendClient.apply(remote, to: &updated[index])
                updatedCount += 1

                let newPrice = updated[index].finalPrice
                let reachedTarget = (updated[index].targetPrice ?? 0) > 0 &&
                    newPrice <= (updated[index].targetPrice ?? 0)
                let dropped = oldPrice > 0 && newPrice < oldPrice * 0.99
                if reachedTarget || dropped {
                    PriceNotifier.notify(
                        title: reachedTarget ? "Đã đạt giá mục tiêu" : "Giá vừa giảm",
                        body: "\(updated[index].title): \(Format.money(oldPrice)) → \(Format.money(newPrice))"
                    )
                }
            } catch {
                failedCount += 1
            }
        }
        return Result(entries: updated, updatedCount: updatedCount, failedCount: failedCount)
    }

    /// Dùng khi iOS đánh thức app ở nền. Backend vẫn là nơi chạy 24/7 chính;
    /// tác vụ nền của iOS chỉ là lớp bổ sung vì hệ điều hành quyết định lịch chạy.
    static func refreshSavedEntries() async {
        let defaults = UserDefaults.standard
        let backendURL = defaults.string(forKey: "soigia.backendURL") ?? ""
        guard !backendURL.isEmpty,
              let data = defaults.data(forKey: "soigia.entries.v1"),
              let entries = try? JSONDecoder().decode([ProductEntry].self, from: data)
        else { return }

        let result = await refresh(entries: entries, backendURL: backendURL)
        if let encoded = try? JSONEncoder().encode(result.entries) {
            defaults.set(encoded, forKey: "soigia.entries.v1")
        }
    }
}

// MARK: - Formatting

enum Format {
    static func money(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "vi_VN")
        formatter.maximumFractionDigits = 0
        return (formatter.string(from: NSNumber(value: value)) ?? "0") + "đ"
    }

    static func compact(_ value: Int) -> String {
        if value >= 1000 {
            let number = Double(value) / 1000
            return String(format: number >= 10 ? "%.0fk" : "%.1fk", number)
        }
        return "\(value)"
    }
}

// MARK: - Main UI

enum SortMode: String, CaseIterable, Identifiable {
    case overall = "Nên mua nhất"
    case cheapest = "Giá cuối thấp"
    case trust = "Tin cậy nhất"
    case sold = "Bán nhiều nhất"
    var id: String { rawValue }
}

struct ContentView: View {
    @StateObject private var store = ProductStore()
    @State private var editingEntry: ProductEntry?
    @State private var searchText = ""
    @State private var platformFilter: Platform?
    @State private var sortMode: SortMode = .overall
    @State private var showingImporter = false
    @State private var importMessage: String?
    @AppStorage("soigia.backendURL") private var backendURL = ""
    @AppStorage("soigia.autoRefreshMinutes") private var autoRefreshMinutes = 15
    @AppStorage("soigia.deviceID") private var deviceID = UUID().uuidString

    private var sortedEntries: [ProductEntry] {
        let filtered = store.entries.filter { entry in
            let matchesPlatform = platformFilter == nil || entry.platform == platformFilter
            let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
            let matchesSearch = query.isEmpty ||
                entry.title.lowercased().contains(query) ||
                entry.shopName.lowercased().contains(query) ||
                (entry.category?.lowercased().contains(query) ?? false)
            return matchesPlatform && matchesSearch
        }
        switch sortMode {
        case .overall:
            return filtered.sorted { store.score(for: $0).overall > store.score(for: $1).overall }
        case .cheapest:
            return filtered.sorted { $0.finalPrice < $1.finalPrice }
        case .trust:
            return filtered.sorted { store.score(for: $0).trust > store.score(for: $1).trust }
        case .sold:
            return filtered.sorted { $0.soldCount > $1.soldCount }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    header
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }

                Section {
                    NavigationLink {
                        SeedingAnalyzerView()
                    } label: {
                        Label("Soi seeding TikTok Shop: review thật hay người thật mua?",
                              systemImage: "person.2.badge.gearshape.fill")
                            .font(.headline)
                            .foregroundColor(.blue)
                    }
                }

                Section {
                    NavigationLink {
                        MarketToolsView()
                    } label: {
                        Label("Săn sale thật: lịch sale, soi sale ảo, hoàn tiền",
                              systemImage: "calendar.badge.clock")
                            .font(.headline)
                            .foregroundColor(.blue)
                    }
                }

                if store.entries.count >= 2 {
                    Section {
                        NavigationLink {
                            PriceComparisonView(store: store)
                        } label: {
                            Label("Phân tích so sánh giá: cái nào rẻ hơn?",
                                  systemImage: "scale.3d")
                                .font(.headline)
                                .foregroundColor(.orange)
                        }
                    }
                }

                Section {
                    Picker("Sàn", selection: $platformFilter) {
                        Text("Tất cả").tag(Platform?.none)
                        ForEach(Platform.allCases) { platform in
                            Text(platform.rawValue).tag(Platform?.some(platform))
                        }
                    }
                    .pickerStyle(.segmented)
                    Picker("Sắp xếp", selection: $sortMode) {
                        ForEach(SortMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                }

                Section("Xếp hạng nên mua") {
                    if sortedEntries.isEmpty {
                        Text("Chưa có sản phẩm. Bấm + để thêm link Shopee hoặc TikTok Shop.")
                            .foregroundColor(.secondary)
                    }
                    ForEach(sortedEntries) { entry in
                        NavigationLink {
                            ProductDetailView(
                                entry: entry,
                                score: store.score(for: entry),
                                history: store.history(for: entry),
                                competitors: store.competitors(for: entry)
                            )
                        } label: {
                            ProductCard(entry: entry, score: store.score(for: entry),
                                        isCheapest: entry.comparablePrice == store.cheapestPrice(for: entry),
                                        previousPrice: store.previousPrice(for: entry))
                        }
                        .swipeActions {
                            Button("Sửa") { editingEntry = entry }
                                .tint(.blue)
                        }
                    }
                    .onDelete { offsets in
                        store.delete(ids: offsets.map { sortedEntries[$0].id })
                    }
                }

                Section("Cập nhật giá liên tục 24/7") {
                    HStack {
                        Label(store.isRefreshing ? "Đang cập nhật giá…" : "Theo dõi giá tự động",
                              systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if store.isRefreshing { ProgressView() }
                    }
                    Picker("Tự làm mới khi app đang mở", selection: $autoRefreshMinutes) {
                        Text("5 phút").tag(5)
                        Text("15 phút").tag(15)
                        Text("30 phút").tag(30)
                        Text("60 phút").tag(60)
                    }
                    Button {
                        Task { await store.refreshAll(backendURL: backendURL) }
                    } label: {
                        Label("Cập nhật giá ngay", systemImage: "bolt.fill")
                    }
                    .disabled(backendURL.trimmingCharacters(in: .whitespaces).isEmpty || store.isRefreshing)

                    Button {
                        Task { await store.syncWatches(backendURL: backendURL, deviceID: deviceID) }
                    } label: {
                        Label("Đồng bộ danh sách để backend canh 24/7", systemImage: "server.rack")
                    }
                    .disabled(backendURL.trimmingCharacters(in: .whitespaces).isEmpty)

                    if let lastRefreshAt = store.lastRefreshAt {
                        Text("Lần cập nhật gần nhất: \(lastRefreshAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                    if let message = store.refreshMessage {
                        Text(message).font(.footnote).foregroundColor(.secondary)
                    }
                    Text("Backend chạy cron mỗi 15 phút kể cả khi bạn đóng app, lưu lịch sử giá và gửi cảnh báo khi đạt giá mục tiêu. iPhone không cho app tự chạy nền liên tục, nên backend mới là trái tim của hệ 24/7.")
                        .font(.footnote).foregroundColor(.secondary)
                }

                Section("Dữ liệu & backend của bạn") {
                    TextField("https://backend-cua-ban.example/soi-gia", text: $backendURL)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                    Text("Để trống nếu chưa có backend. Khi đã có, app gửi link sản phẩm tới backend của bạn để lấy dữ liệu chuẩn hóa; API key nằm ở backend, không nằm trong IPA.")
                        .font(.footnote).foregroundColor(.secondary)
                    Button("Nhập dữ liệu JSON") { showingImporter = true }
                    if let exportURL = store.exportURL() {
                        ShareLink(item: exportURL) {
                            Label("Xuất / chia sẻ dữ liệu JSON", systemImage: "square.and.arrow.up")
                        }
                    }
                    if let importMessage {
                        Text(importMessage).font(.footnote).foregroundColor(.secondary)
                    }
                }

                Section("Cách lấy dữ liệu") {
                    Text("Dán link, quét ảnh chụp màn hình bằng OCR, hoặc gọi backend của bạn. API công khai của Shopee/TikTok Shop không mở cho việc quét toàn sàn, nên app không cào dữ liệu trái điều khoản và không bắt đăng nhập tài khoản sàn.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(
                LinearGradient(
                    colors: [Color.white,
                             Color(red: 0.90, green: 0.96, blue: 1.00),
                             Color(red: 0.78, green: 0.90, blue: 1.00)],
                    startPoint: .top, endPoint: .bottom
                )
                .ignoresSafeArea()
            )
            .tint(Color(red: 0.05, green: 0.45, blue: 0.95))
            .preferredColorScheme(.light)
            .navigationTitle("Soi Giá Thật")
            .searchable(text: $searchText, prompt: "Tìm sản phẩm, shop, nhóm so sánh")
            .refreshable {
                await store.refreshAll(backendURL: backendURL)
            }
            .task(id: "\(backendURL)-\(autoRefreshMinutes)") {
                await PriceNotifier.requestPermission()
                while !Task.isCancelled {
                    if !backendURL.trimmingCharacters(in: .whitespaces).isEmpty {
                        await store.refreshAll(backendURL: backendURL)
                    }
                    try? await Task.sleep(nanoseconds: UInt64(autoRefreshMinutes) * 60 * 1_000_000_000)
                }
            }
            .fileImporter(isPresented: $showingImporter,
                          allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    do {
                        try store.importEntries(from: url)
                        importMessage = "Đã nhập dữ liệu thành công."
                    } catch {
                        importMessage = "Không đọc được file JSON này."
                    }
                case .failure:
                    importMessage = "Bạn đã hủy nhập dữ liệu."
                }
            }
            .toolbar {
                Button {
                    editingEntry = ProductEntry()
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
            }
            .sheet(item: $editingEntry) { entry in
                ProductEditorView(entry: entry) { saved in
                    store.upsert(saved)
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("So giá • Lượt bán • Review thật")
                .font(.title2.bold())
                .foregroundColor(.white)
            Text("Điểm tổng = 70% độ tin cậy + 30% lợi thế giá. Review sạch chiếm trọng số lớn nhất.")
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.9))
            HStack(spacing: 14) {
                Label("\(store.entries.count) sản phẩm", systemImage: "shippingbox.fill")
                Label("\(store.entries.filter { ($0.targetPrice ?? 0) > 0 && $0.finalPrice <= ($0.targetPrice ?? 0) }.count) đạt giá mục tiêu",
                      systemImage: "target")
            }
            .font(.caption.bold())
            .foregroundColor(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(
            LinearGradient(
                colors: [Color(red: 0.05, green: 0.38, blue: 0.95),
                         Color(red: 0.10, green: 0.62, blue: 1.00),
                         Color(red: 0.55, green: 0.85, blue: 1.00)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        )
        .cornerRadius(26)
        .shadow(color: Color.blue.opacity(0.28), radius: 18, y: 10)
        .padding(.vertical, 6)
    }
}


// MARK: - Phân tích so sánh giá trực tiếp

struct PriceComparisonView: View {
    @ObservedObject var store: ProductStore
    @State private var firstID: UUID?
    @State private var secondID: UUID?

    private var first: ProductEntry? {
        store.entries.first { $0.id == firstID } ?? store.entries.first
    }
    private var second: ProductEntry? {
        store.entries.first { $0.id == secondID }
            ?? store.entries.first { $0.id != first?.id }
    }

    var body: some View {
        List {
            Section("Chọn 2 lựa chọn để đối đầu") {
                picker(title: "Lựa chọn A", selection: $firstID)
                picker(title: "Lựa chọn B", selection: $secondID)
                Text("Nên chọn hai sản phẩm cùng nhóm và nhập đúng quy cách, ví dụ cùng tính theo 1 cái, 100ml hoặc 1kg.")
                    .font(.caption).foregroundColor(.secondary)
            }

            if let first, let second, first.id != second.id {
                analysis(first: first, second: second)
            } else {
                Section {
                    Text("Hãy chọn hai sản phẩm khác nhau để phân tích.")
                        .foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle("So sánh giá")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if firstID == nil { firstID = store.entries.first?.id }
            if secondID == nil {
                secondID = store.entries.first { $0.id != firstID }?.id
            }
        }
    }

    private func picker(title: String, selection: Binding<UUID?>) -> some View {
        Picker(title, selection: selection) {
            ForEach(store.entries) { entry in
                Text("\(entry.platform.rawValue) • \(entry.title)")
                    .tag(UUID?.some(entry.id))
            }
        }
    }

    @ViewBuilder
    private func analysis(first: ProductEntry, second: ProductEntry) -> some View {
        let firstScore = store.score(for: first)
        let secondScore = store.score(for: second)
        let cheaper = first.comparablePrice <= second.comparablePrice ? first : second
        let expensive = cheaper.id == first.id ? second : first
        let cheaperScore = cheaper.id == first.id ? firstScore : secondScore
        let expensiveScore = cheaper.id == first.id ? secondScore : firstScore
        let difference = abs(first.comparablePrice - second.comparablePrice)
        let percent = expensive.comparablePrice > 0
            ? difference / expensive.comparablePrice * 100 : 0
        let trustDifference = expensiveScore.trust - cheaperScore.trust
        let recommendation = recommend(
            cheaper: cheaper, expensive: expensive,
            cheaperScore: cheaperScore, expensiveScore: expensiveScore,
            percent: percent
        )

        Section("Kết luận nhanh") {
            VStack(alignment: .leading, spacing: 10) {
                Label("\(cheaper.platform.rawValue) rẻ hơn \(Format.money(difference))/\(cheaper.unitLabel)",
                      systemImage: "trophy.fill")
                    .font(.title3.bold())
                    .foregroundColor(.green)
                Text("Rẻ hơn \(String(format: "%.1f", percent))% theo giá quy đổi. Giá cuối phải trả: \(cheaper.platform.rawValue) \(Format.money(cheaper.finalPrice)) so với \(expensive.platform.rawValue) \(Format.money(expensive.finalPrice)).")
                    .font(.subheadline)
                Divider()
                Label(recommendation.title, systemImage: "checkmark.seal.fill")
                    .font(.headline)
                    .foregroundColor(.orange)
                Text(recommendation.reason)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                if trustDifference > 0, difference > 0 {
                    Text("Nếu chọn nơi đắt hơn, bạn trả thêm \(Format.money(difference))/\(expensive.unitLabel) để đổi lấy \(String(format: "%.0f", trustDifference)) điểm tin cậy, tức khoảng \(Format.money(difference / trustDifference)) cho mỗi điểm tin cậy.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 4)
        }

        Section("Biểu đồ giá quy đổi") {
            priceBar(entry: first)
            priceBar(entry: second)
        }

        Section("Đối đầu từng tiêu chí") {
            compareRow("Giá niêm yết", first: Format.money(first.price),
                       second: Format.money(second.price),
                       winner: lowerWinner(first.price, second.price))
            compareRow("Phí ship", first: Format.money(first.shippingFee),
                       second: Format.money(second.shippingFee),
                       winner: lowerWinner(first.shippingFee, second.shippingFee))
            compareRow("Voucher giảm", first: Format.money(first.voucher),
                       second: Format.money(second.voucher),
                       winner: higherWinner(first.voucher, second.voucher))
            compareRow("Giá cuối phải trả", first: Format.money(first.finalPrice),
                       second: Format.money(second.finalPrice),
                       winner: lowerWinner(first.finalPrice, second.finalPrice))
            compareRow("Giá quy đổi", first: "\(Format.money(first.comparablePrice))/\(first.unitLabel)",
                       second: "\(Format.money(second.comparablePrice))/\(second.unitLabel)",
                       winner: lowerWinner(first.comparablePrice, second.comparablePrice))
            compareRow("Đã bán", first: Format.compact(first.soldCount),
                       second: Format.compact(second.soldCount),
                       winner: higherWinner(Double(first.soldCount), Double(second.soldCount)))
            compareRow("Sao đánh giá", first: String(format: "%.1f", first.rating),
                       second: String(format: "%.1f", second.rating),
                       winner: higherWinner(first.rating, second.rating))
            compareRow("Review sạch", first: "\(Int(firstScore.reviewScore.rounded())) điểm",
                       second: "\(Int(secondScore.reviewScore.rounded())) điểm",
                       winner: higherWinner(firstScore.reviewScore, secondScore.reviewScore))
            compareRow("Điểm shop", first: "\(Int(firstScore.shopScore.rounded())) điểm",
                       second: "\(Int(secondScore.shopScore.rounded())) điểm",
                       winner: higherWinner(firstScore.shopScore, secondScore.shopScore))
            compareRow("Độ tin cậy", first: "\(Int(firstScore.trust.rounded())) điểm",
                       second: "\(Int(secondScore.trust.rounded())) điểm",
                       winner: higherWinner(firstScore.trust, secondScore.trust))
            compareRow("Giá hiệu dụng theo tin cậy",
                       first: Format.money(effectivePrice(first, score: firstScore)),
                       second: Format.money(effectivePrice(second, score: secondScore)),
                       winner: lowerWinner(effectivePrice(first, score: firstScore),
                                           effectivePrice(second, score: secondScore)))
        }

        Section("Giải thích") {
            Text("Giá hiệu dụng = giá quy đổi chia cho độ tin cậy. Nó trả lời câu hỏi: nếu tính cả rủi ro review ảo và shop yếu, lựa chọn nào thực sự đáng tiền hơn. Chỉ nhìn rẻ nhất thì chọn nơi có giá quy đổi thấp nhất; mua cân bằng thì đọc phần kết luận nhanh.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    private func priceBar(entry: ProductEntry) -> some View {
        let maxPrice = max(first?.comparablePrice ?? 1, second?.comparablePrice ?? 1, 1)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("\(entry.platform.rawValue) • \(entry.shopName.isEmpty ? entry.title : entry.shopName)")
                    .font(.subheadline.bold())
                    .lineLimit(1)
                Spacer()
                Text("\(Format.money(entry.comparablePrice))/\(entry.unitLabel)")
                    .bold()
            }
            GeometryReader { geometry in
                RoundedRectangle(cornerRadius: 6)
                    .fill(entry.platform.color)
                    .frame(width: max(24, geometry.size.width * CGFloat(entry.comparablePrice / maxPrice)),
                           height: 16)
            }
            .frame(height: 16)
        }
        .padding(.vertical, 3)
    }

    private func compareRow(_ title: String, first: String, second: String, winner: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundColor(.secondary)
            HStack {
                valueLabel(first, isWinner: winner == 0)
                Spacer()
                Text("vs").font(.caption).foregroundColor(.secondary)
                Spacer()
                valueLabel(second, isWinner: winner == 1)
            }
        }
    }

    private func valueLabel(_ value: String, isWinner: Bool) -> some View {
        HStack(spacing: 4) {
            if isWinner {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            }
            Text(value)
                .font(.subheadline)
                .fontWeight(isWinner ? .bold : .regular)
                .foregroundColor(isWinner ? .green : .primary)
        }
    }

    /// 0 = lựa chọn A thắng, 1 = lựa chọn B thắng, -1 = hòa.
    private func lowerWinner(_ first: Double, _ second: Double) -> Int {
        if first == second { return -1 }
        return first < second ? 0 : 1
    }

    private func higherWinner(_ first: Double, _ second: Double) -> Int {
        if first == second { return -1 }
        return first > second ? 0 : 1
    }

    private func effectivePrice(_ entry: ProductEntry, score: ScoreBreakdown) -> Double {
        guard score.trust > 0 else { return entry.comparablePrice }
        return entry.comparablePrice / (score.trust / 100)
    }

    private func recommend(cheaper: ProductEntry, expensive: ProductEntry,
                           cheaperScore: ScoreBreakdown, expensiveScore: ScoreBreakdown,
                           percent: Double) -> (title: String, reason: String) {
        let trustGap = expensiveScore.trust - cheaperScore.trust
        if trustGap <= 5 {
            return ("Nên chọn \(cheaper.platform.rawValue)",
                    "Nơi rẻ hơn không thua đáng kể về độ tin cậy, nên không có lý do trả thêm.")
        }
        if trustGap >= 15 && percent <= 15 {
            return ("Cân bằng nhất là \(expensive.platform.rawValue)",
                    "Đắt hơn không nhiều nhưng độ tin cậy cao hơn rõ rệt, review và shop an toàn hơn.")
        }
        if percent >= 25 && trustGap < 20 {
            return ("Nên chọn \(cheaper.platform.rawValue)",
                    "Chênh giá quá lớn so với phần tin cậy tăng thêm. Kiểm tra kỹ review 1–3 sao trước khi chốt.")
        }
        let balanced = cheaperScore.overall >= expensiveScore.overall ? cheaper : expensive
        return ("Nên chọn \(balanced.platform.rawValue)",
                "Đây là lựa chọn có điểm tổng cao hơn khi gộp giá quy đổi, lượt bán, review sạch và uy tín shop.")
    }
}

struct ProductCard: View {
    let entry: ProductEntry
    let score: ScoreBreakdown
    let isCheapest: Bool
    var previousPrice: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(entry.platform.rawValue)
                    .font(.caption.bold())
                    .foregroundColor(.white)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(entry.platform.color)
                    .cornerRadius(8)
                if isCheapest {
                    Text("RẺ NHẤT NHÓM")
                        .font(.caption.bold())
                        .foregroundColor(.green)
                }
                if let target = entry.targetPrice, target > 0, entry.finalPrice <= target {
                    Text("ĐẠT GIÁ MỤC TIÊU")
                        .font(.caption.bold())
                        .foregroundColor(.blue)
                }
                Spacer()
                Text("\(Int(score.overall.rounded())) điểm")
                    .font(.headline)
                    .foregroundColor(scoreColor(score.overall))
            }
            Text(entry.title).font(.headline).lineLimit(2)
            HStack(spacing: 12) {
                Label("\(Format.money(entry.comparablePrice))/\(entry.unitLabel)", systemImage: "tag.fill")
                Label("Đã bán \(Format.compact(entry.soldCount))", systemImage: "cart.fill")
                Label(String(format: "%.1f", entry.rating), systemImage: "star.fill")
            }
            .font(.subheadline)
            Text("\(score.recommendation) • Tin cậy \(Int(score.trust.rounded())) • Review nghi ngờ \(score.suspiciousReviewCount)/\(score.reviewSampleCount) • Shop: \(entry.shopName.isEmpty ? "Chưa nhập" : entry.shopName)")
                .font(.caption)
                .foregroundColor(.secondary)
            if let previousPrice, previousPrice != entry.finalPrice {
                let down = entry.finalPrice < previousPrice
                Label("\(down ? "Giảm" : "Tăng") \(Format.money(abs(entry.finalPrice - previousPrice))) so với lần trước",
                      systemImage: down ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                    .font(.caption.bold())
                    .foregroundColor(down ? .green : .red)
            }
            if let checkedAt = entry.lastCheckedAt {
                Text("Giá kiểm tra lúc \(checkedAt.formatted(date: .abbreviated, time: .shortened))\(entry.priceSource.map { " • \($0)" } ?? "")")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

struct ProductDetailView: View {
    let entry: ProductEntry
    let score: ScoreBreakdown
    var history: [PriceSnapshot] = []
    var competitors: [ProductEntry] = []

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(entry.title).font(.title3.bold())
                    Text("\(entry.platform.rawValue) • \(entry.shopName)")
                        .foregroundColor(.secondary)
                    HStack {
                        Text(Format.money(entry.finalPrice))
                            .font(.title2.bold())
                            .foregroundColor(.orange)
                        Spacer()
                        Text("\(Int(score.overall.rounded()))/100")
                            .font(.title2.bold())
                            .foregroundColor(scoreColor(score.overall))
                    }
                    Text("Giá \(Format.money(entry.price)) + ship \(Format.money(entry.shippingFee)) − voucher \(Format.money(entry.voucher))")
                        .font(.caption).foregroundColor(.secondary)
                    Text("Đã bán \(entry.soldCount) • \(String(format: "%.1f", entry.rating)) sao • \(entry.reviewCount) đánh giá")
                        .font(.subheadline)
                    if let checkedAt = entry.lastCheckedAt {
                        Text("Cập nhật giá: \(checkedAt.formatted(date: .abbreviated, time: .shortened))\(entry.priceSource.map { " • Nguồn: \($0)" } ?? "")")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    if let url = URL(string: entry.url), entry.url.hasPrefix("http") {
                        Link("Mở sản phẩm trên sàn", destination: url)
                    }
                }
            }

            Section("Điểm thành phần") {
                ScoreRow(title: "Độ tin cậy tổng", value: score.trust)
                ScoreRow(title: "Lợi thế giá", value: score.priceValue)
                ScoreRow(title: "Review sạch", value: score.reviewScore)
                ScoreRow(title: "Shop", value: score.shopScore)
                ScoreRow(title: "Sao đánh giá", value: score.ratingScore)
                ScoreRow(title: "Lượt bán", value: score.soldScore)
            }

            if !score.flags.isEmpty {
                Section("Cảnh báo cần xem") {
                    ForEach(score.flags, id: \.self) { flag in
                        Label(flag, systemImage: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                    }
                }
            }

            if competitors.count > 1 {
                Section("So cùng nhóm: \(entry.category ?? entry.title)") {
                    ForEach(competitors) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.platform.rawValue).font(.subheadline.bold())
                                Text(item.shopName.isEmpty ? "Chưa nhập shop" : item.shopName)
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(Format.money(item.finalPrice)).bold()
                                Text("\(Format.money(item.comparablePrice))/\(item.unitLabel) • Đã bán \(Format.compact(item.soldCount))")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            if item.id == entry.id {
                                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                            }
                        }
                    }
                }
            }

            if !history.isEmpty {
                Section("Lịch sử giá cuối") {
                    PriceHistoryChart(history: history)
                        .frame(height: 120)
                    ForEach(history.reversed()) { snapshot in
                        HStack {
                            Text(snapshot.date, style: .date)
                            Spacer()
                            Text(Format.money(snapshot.finalPrice)).bold()
                        }
                        .font(.subheadline)
                    }
                }
            }

            if score.reviewSampleCount > 0 {
                Section("Tổng kết review") {
                    HStack {
                        Text("Mẫu đã soi")
                        Spacer()
                        Text("\(score.reviewSampleCount)").bold()
                    }
                    HStack {
                        Text("Bị gắn cờ")
                        Spacer()
                        Text("\(score.suspiciousReviewCount)").bold()
                            .foregroundColor(score.suspiciousReviewCount > 0 ? .red : .green)
                    }
                    ForEach(score.repeatedComplaints, id: \.self) { complaint in
                        Label(complaint, systemImage: "repeat.circle.fill")
                            .foregroundColor(.orange)
                    }
                }
            }

            if !score.verdicts.isEmpty {
                Section("Lọc đánh giá mẫu") {
                    ForEach(score.verdicts) { verdict in
                        VStack(alignment: .leading, spacing: 4) {
                            Label(verdict.label,
                                  systemImage: verdict.isSuspicious ? "flag.fill" : "checkmark.seal.fill")
                                .font(.caption.bold())
                                .foregroundColor(verdict.isSuspicious ? .red : .green)
                            Text(verdict.text).font(.subheadline)
                        }
                    }
                }
            }
        }
        .navigationTitle("Kết quả soi")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ScoreRow: View {
    let title: String
    let value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.rounded()))").bold()
            }
            ProgressView(value: min(max(value, 0), 100), total: 100)
                .tint(scoreColor(value))
        }
    }
}

struct PriceHistoryChart: View {
    let history: [PriceSnapshot]

    var body: some View {
        GeometryReader { geometry in
            let prices = history.map(\.finalPrice)
            let minPrice = prices.min() ?? 0
            let maxPrice = prices.max() ?? 1
            let range = max(maxPrice - minPrice, 1)
            ZStack(alignment: .bottomLeading) {
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(history) { snapshot in
                        VStack(spacing: 4) {
                            Text("\(Int(snapshot.finalPrice / 1000))k")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            RoundedRectangle(cornerRadius: 5)
                                .fill(snapshot.finalPrice == minPrice ? Color.green : Color.orange)
                                .frame(height: max(18, CGFloat((snapshot.finalPrice - minPrice) / range) * (geometry.size.height - 34) + 18))
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }
}

func scoreColor(_ value: Double) -> Color {
    if value >= 75 { return .green }
    if value >= 55 { return .orange }
    return .red
}

// MARK: - Editor

struct ProductEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ProductEntry
    @State private var photoItem: PhotosPickerItem?
    @State private var recognizedText = ""
    @State private var statusMessage: String?
    @State private var isWorking = false
    @AppStorage("soigia.backendURL") private var backendURL = ""
    let onSave: (ProductEntry) -> Void

    init(entry: ProductEntry, onSave: @escaping (ProductEntry) -> Void) {
        _draft = State(initialValue: entry)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Sản phẩm") {
                    Picker("Sàn", selection: $draft.platform) {
                        ForEach(Platform.allCases) { platform in
                            Text(platform.rawValue).tag(platform)
                        }
                    }
                    TextField("Link sản phẩm", text: $draft.url)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .onChange(of: draft.url) { newValue in
                            if let detected = Platform.detect(from: newValue) {
                                draft.platform = detected
                            }
                        }
                    TextField("Tên sản phẩm", text: $draft.title)
                    TextField("Nhóm so sánh, ví dụ: Tai nghe Bluetooth X",
                              text: Binding(
                                get: { draft.category ?? "" },
                                set: { draft.category = $0.isEmpty ? nil : $0 }
                              ))
                    Text("Chỉ những sản phẩm cùng nhóm mới được so lợi thế giá với nhau.")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section("Lấy dữ liệu nhanh") {
                    PhotosPicker(selection: $photoItem, matching: .images) {
                        Label("Quét ảnh chụp màn hình bằng OCR", systemImage: "text.viewfinder")
                    }
                    .onChange(of: photoItem) { newItem in
                        guard let newItem else { return }
                        Task { await runOCR(item: newItem) }
                    }

                    if !backendURL.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button {
                            Task { await fetchFromBackend() }
                        } label: {
                            Label("Lấy dữ liệu từ backend của tôi", systemImage: "server.rack")
                        }
                        .disabled(draft.url.isEmpty || isWorking)
                    }

                    if isWorking {
                        HStack {
                            ProgressView()
                            Text("Đang xử lý…").foregroundColor(.secondary)
                        }
                    }
                    if let statusMessage {
                        Text(statusMessage).font(.footnote).foregroundColor(.secondary)
                    }
                    if !recognizedText.isEmpty {
                        DisclosureGroup("Chữ OCR nhận diện được") {
                            Text(recognizedText)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                    }
                    Text("OCR tự điền giá, lượt bán, sao, số review và Mall nếu đọc được. Bạn vẫn nên kiểm tra lại trước khi lưu.")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section("Giá cuối") {
                    numberField("Giá bán (đ)", value: $draft.price)
                    numberField("Phí ship (đ)", value: $draft.shippingFee)
                    numberField("Voucher giảm (đ)", value: $draft.voucher)
                    HStack {
                        Text("Giá phải trả")
                        Spacer()
                        Text(Format.money(draft.finalPrice)).bold().foregroundColor(.orange)
                    }
                    HStack {
                        Text("Quy cách")
                        Spacer()
                        TextField("1", value: Binding(
                            get: { draft.quantity ?? 1 },
                            set: { draft.quantity = $0 > 0 ? $0 : nil }
                        ), format: .number)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                        TextField("cái / ml / g", text: Binding(
                            get: { draft.unitName ?? "" },
                            set: { draft.unitName = $0.isEmpty ? nil : $0 }
                        ))
                        .multilineTextAlignment(.trailing)
                        .frame(width: 110)
                    }
                    HStack {
                        Text("Giá quy đổi")
                        Spacer()
                        Text("\(Format.money(draft.comparablePrice))/\(draft.unitLabel)")
                            .bold().foregroundColor(.green)
                    }
                    Text("Ví dụ lốc 2 chai 500ml: nhập quy cách 1000 ml. App sẽ so giá mỗi ml thay vì so giá cả lốc.")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section("Lượt bán & đánh giá") {
                    intField("Đã bán", value: $draft.soldCount)
                    numberField("Số sao trung bình", value: $draft.rating)
                    intField("Số lượng đánh giá", value: $draft.reviewCount)
                }

                Section("Giá mục tiêu & ghi chú") {
                    HStack {
                        Text("Báo khi giá cuối ≤ (đ)")
                        Spacer()
                        TextField("0", value: Binding(
                            get: { draft.targetPrice ?? 0 },
                            set: { draft.targetPrice = $0 > 0 ? $0 : nil }
                        ), format: .number)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 130)
                    }
                    if let target = draft.targetPrice, target > 0, draft.finalPrice <= target {
                        Label("Đã đạt giá mục tiêu", systemImage: "target")
                            .foregroundColor(.blue)
                    }
                    TextField("Ghi chú riêng", text: Binding(
                        get: { draft.notes ?? "" },
                        set: { draft.notes = $0.isEmpty ? nil : $0 }
                    ))
                }

                Section("Shop") {
                    TextField("Tên shop", text: $draft.shopName)
                    Toggle("Mall / Official Store", isOn: $draft.isMall)
                    intField("Tuổi shop (tháng)", value: $draft.shopAgeMonths)
                    numberField("Điểm shop", value: $draft.shopRating)
                    numberField("Tỉ lệ phản hồi (%)", value: $draft.responseRate)
                }

                Section("Dán mẫu đánh giá, mỗi dòng một review") {
                    TextEditor(text: $draft.reviewsText)
                        .frame(minHeight: 150)
                    Text("Ví dụ: 5| Pin dùng 5 giờ nhưng mic hơi rè. Nên dán cả review 1–3 sao và 5 sao.")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .navigationTitle(draft.title.isEmpty ? "Thêm sản phẩm" : "Sửa sản phẩm")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu & chấm điểm") {
                        onSave(draft)
                        dismiss()
                    }
                    .disabled(draft.title.trimmingCharacters(in: .whitespaces).isEmpty || draft.price <= 0)
                }
            }
        }
    }

    @MainActor
    private func runOCR(item: PhotosPickerItem) async {
        isWorking = true
        statusMessage = nil
        defer { isWorking = false }
        do {
            guard let data = try await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data) else {
                statusMessage = "Không đọc được ảnh đã chọn."
                return
            }
            let text = try await ScreenshotOCR.recognizeText(in: image)
            recognizedText = text
            ScreenshotOCR.apply(text: text, to: &draft)
            statusMessage = text.isEmpty
                ? "OCR không đọc được chữ trong ảnh này."
                : "Đã điền các số OCR đọc được, bạn kiểm tra lại nhé."
        } catch {
            statusMessage = "OCR thất bại, bạn nhập tay giúp mình."
        }
    }

    @MainActor
    private func fetchFromBackend() async {
        isWorking = true
        statusMessage = nil
        defer { isWorking = false }
        do {
            let remote = try await BackendClient.fetch(
                link: draft.url,
                platform: draft.platform,
                backendURL: backendURL.trimmingCharacters(in: .whitespaces)
            )
            BackendClient.apply(remote, to: &draft)
            statusMessage = "Đã lấy dữ liệu từ backend của bạn."
        } catch {
            statusMessage = "Backend chưa trả dữ liệu hợp lệ. Kiểm tra URL HTTPS và định dạng JSON."
        }
    }

    private func numberField(_ title: String, value: Binding<Double>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("0", value: value, format: .number)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .frame(width: 130)
        }
    }

    private func intField(_ title: String, value: Binding<Int>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("0", value: value, format: .number)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .frame(width: 130)
        }
    }
}

// MARK: - Soi seeding TikTok Shop

struct SeedingInput {
    var productName: String = ""
    var soldCount: Int = 0
    var reviewCount: Int = 0
    var rating: Double = 0
    var fiveStarPercent: Double = 0
    var photoVideoPercent: Double = 0
    var newAccountPercent: Double = 0
    var recentReviewPercent: Double = 0
    var reviewsText: String = ""
}

struct SeedingFlag: Identifiable {
    let id = UUID()
    let title: String
    let detail: String
    let points: Int
    let isPositive: Bool
}

struct SeedingResult {
    let authenticityScore: Int
    let seedingRisk: Int
    let verdict: String
    let advice: String
    let flags: [SeedingFlag]
    let sampleCount: Int
    let suspiciousSampleCount: Int
    let specificSampleCount: Int
}

enum SeedingEngine {
    static func analyze(_ input: SeedingInput) -> SeedingResult {
        var score = 100
        var flags: [SeedingFlag] = []

        func deduct(_ points: Int, _ title: String, _ detail: String) {
            score -= points
            flags.append(SeedingFlag(title: title, detail: detail, points: -points, isPositive: false))
        }
        func bonus(_ points: Int, _ title: String, _ detail: String) {
            score += points
            flags.append(SeedingFlag(title: title, detail: detail, points: points, isPositive: true))
        }

        if input.fiveStarPercent >= 95 {
            deduct(16, "5 sao gần như tuyệt đối", "\(Int(input.fiveStarPercent))% review là 5 sao. Sản phẩm thật hiếm khi sạch đến vậy.")
        } else if input.fiveStarPercent >= 90 {
            deduct(10, "Tỷ lệ 5 sao rất cao", "\(Int(input.fiveStarPercent))% review là 5 sao, ít review 3-4 sao tự nhiên.")
        } else if input.fiveStarPercent >= 80 {
            deduct(5, "Tỷ lệ 5 sao cao", "\(Int(input.fiveStarPercent))% review là 5 sao.")
        } else if input.fiveStarPercent > 0 && input.fiveStarPercent < 75 {
            bonus(4, "Phân bố sao tự nhiên", "Có đủ review 3-4 sao như trải nghiệm mua thật.")
        }

        if input.rating >= 4.9 && input.reviewCount >= 500 {
            deduct(8, "Sao trung bình quá hoàn hảo", "\(String(format: "%.1f", input.rating)) sao với \(input.reviewCount) review là mức cần soi kỹ.")
        }

        if input.photoVideoPercent > 0 && input.photoVideoPercent < 10 {
            deduct(12, "Rất ít ảnh/video thật", "Chỉ \(Int(input.photoVideoPercent))% review có ảnh hoặc video.")
        } else if input.photoVideoPercent >= 10 && input.photoVideoPercent < 25 {
            deduct(6, "Ít ảnh/video thật", "\(Int(input.photoVideoPercent))% review có ảnh hoặc video.")
        } else if input.photoVideoPercent >= 40 {
            bonus(6, "Nhiều ảnh/video thật", "\(Int(input.photoVideoPercent))% review có ảnh hoặc video, dấu hiệu người mua thật.")
        }

        if input.newAccountPercent >= 50 {
            deduct(16, "Nhiều tài khoản mới", "\(Int(input.newAccountPercent))% người review là tài khoản mới, không avatar hoặc ít hoạt động.")
        } else if input.newAccountPercent >= 35 {
            deduct(10, "Tài khoản đáng ngờ khá nhiều", "\(Int(input.newAccountPercent))% người review có dấu hiệu tài khoản mới.")
        } else if input.newAccountPercent >= 20 {
            deduct(5, "Có tài khoản mới", "\(Int(input.newAccountPercent))% người review là tài khoản mới hoặc ít hoạt động.")
        }

        if input.recentReviewPercent >= 60 {
            deduct(15, "Review dồn cục gần đây", "\(Int(input.recentReviewPercent))% review xuất hiện trong 7 ngày gần nhất.")
        } else if input.recentReviewPercent >= 40 {
            deduct(9, "Review tăng đột biến", "\(Int(input.recentReviewPercent))% review xuất hiện trong 7 ngày gần nhất.")
        } else if input.recentReviewPercent >= 25 {
            deduct(4, "Review gần đây hơi nhiều", "\(Int(input.recentReviewPercent))% review xuất hiện trong 7 ngày gần nhất.")
        }

        if input.soldCount > 0 && input.reviewCount > 0 {
            let ratio = Double(input.reviewCount) / Double(input.soldCount)
            if ratio < 0.005 {
                deduct(10, "Bán rất nhiều nhưng ít review", "Tỷ lệ review trên lượt bán chỉ \(String(format: "%.2f", ratio * 100))%, cần kiểm tra đơn ảo.")
            } else if ratio > 0.35 {
                deduct(10, "Review nhiều bất thường", "Tỷ lệ review trên lượt bán tới \(String(format: "%.0f", ratio * 100))%, cao hơn thói quen mua thật.")
            } else if ratio >= 0.02 && ratio <= 0.20 {
                bonus(4, "Tỷ lệ review hợp lý", "Số review so với lượt bán nằm trong khoảng thường thấy ở người mua thật.")
            }
        }

        let sample = analyzeSample(input.reviewsText)
        if sample.total > 0 {
            let suspiciousRatio = Double(sample.suspicious) / Double(sample.total)
            if suspiciousRatio >= 0.5 {
                deduct(20, "Mẫu review nhiều văn mẫu", "\(sample.suspicious)/\(sample.total) review mẫu trùng lặp, chung chung, chưa dùng đã khen hoặc sao cao nhưng chữ chê.")
            } else if suspiciousRatio >= 0.3 {
                deduct(13, "Mẫu review đáng ngờ", "\(sample.suspicious)/\(sample.total) review mẫu có dấu hiệu seeding.")
            } else if suspiciousRatio >= 0.15 {
                deduct(6, "Một số review mẫu đáng ngờ", "\(sample.suspicious)/\(sample.total) review mẫu có dấu hiệu seeding.")
            }
            let specificRatio = Double(sample.specific) / Double(sample.total)
            if specificRatio >= 0.5 {
                bonus(7, "Review có trải nghiệm cụ thể", "\(sample.specific)/\(sample.total) review mẫu nhắc chi tiết thật như size, chất liệu, thời gian dùng hoặc lỗi gặp phải.")
            }
            if sample.duplicate > 0 {
                deduct(min(12, sample.duplicate * 3), "Review trùng hoặc gần trùng", "Có \(sample.duplicate) review mẫu giống nhau bất thường.")
            }
        } else {
            deduct(5, "Chưa có mẫu review", "Dán vài chục review mẫu để phân tích chính xác hơn.")
        }

        let finalScore = min(100, max(0, score))
        let risk = 100 - finalScore
        let verdict: String
        let advice: String
        if finalScore >= 80 {
            verdict = "Khá giống người thật mua"
            advice = "Review có nhiều dấu hiệu tự nhiên. Vẫn nên đọc review 1-3 sao để biết lỗi thật của sản phẩm."
        } else if finalScore >= 65 {
            verdict = "Tương đối đáng tin"
            advice = "Có một vài dấu hiệu seeding nhưng chưa quá nặng. Ưu tiên xem review có ảnh/video và review chê cụ thể."
        } else if finalScore >= 50 {
            verdict = "Nghi seeding rõ"
            advice = "Đừng tin điểm sao trung bình. Chỉ nên mua nếu giá thật sự tốt và shop có chính sách đổi trả rõ ràng."
        } else {
            verdict = "Rủi ro seeding cao"
            advice = "Nhiều dấu hiệu review không tự nhiên. Nên tránh hoặc tìm sản phẩm tương tự ở shop khác để đối chiếu."
        }

        return SeedingResult(
            authenticityScore: finalScore,
            seedingRisk: risk,
            verdict: verdict,
            advice: advice,
            flags: flags.sorted { abs($0.points) > abs($1.points) },
            sampleCount: sample.total,
            suspiciousSampleCount: sample.suspicious,
            specificSampleCount: sample.specific
        )
    }

    private static func analyzeSample(_ text: String) -> (total: Int, suspicious: Int, specific: Int, duplicate: Int) {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var tokenSets: [Set<String>] = []
        var suspicious = 0
        var specific = 0
        var duplicate = 0

        let generic = ["ung ho shop", "san pham tuyet voi", "chat luong vuot mong doi", "hang dep giao nhanh", "rat hai long", "dang dong tien", "se mua lai", "shop uy tin"]
        let gift = ["tang qua", "doi qua", "hoan tien", "nhan xu", "lay xu", "cho 5 sao"]
        let unused = ["chua dung", "chua su dung", "chua test", "moi nhan chua"]
        let detail = ["size", "kich thuoc", "mau", "vai", "chat lieu", "pin", "mui", "cm", "kg", "ml", "dung duoc", "sau khi dung", "bi loi", "hong", "rach", "khac hinh", "vua", "chat", "rong"]
        let negative = ["hong", "loi", "rach", "khac hinh", "mong", "yeu", "nong", "ngua", "kich ung", "hang gia", "that vong", "kem", "giao cham"]

        for line in lines {
            var content = line
            var star: Double?
            let parts = line.split(separator: "|", maxSplits: 2).map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count >= 2, let value = Double(parts[0]) {
                star = value
                content = parts.last ?? line
            }
            let normalized = normalize(content)
            var reasons = 0

            if seen.contains(normalized) {
                duplicate += 1
                reasons += 1
            } else {
                let tokens = Set(normalized.split(separator: " ").map(String.init))
                let nearDuplicate = tokenSets.contains { old in
                    let union = tokens.union(old).count
                    return union > 0 && Double(tokens.intersection(old).count) / Double(union) >= 0.82
                }
                if nearDuplicate {
                    duplicate += 1
                    reasons += 1
                }
                tokenSets.append(tokens)
            }
            seen.insert(normalized)

            if generic.contains(where: { normalized.contains($0) }) { reasons += 1 }
            if gift.contains(where: { normalized.contains($0) }) { reasons += 1 }
            if unused.contains(where: { normalized.contains($0) }) { reasons += 1 }
            if content.count < 18 { reasons += 1 }
            if let star, star >= 4, negative.contains(where: { normalized.contains($0) }) { reasons += 1 }

            let isSpecific = content.count >= 45 ||
                content.rangeOfCharacter(from: .decimalDigits) != nil ||
                detail.contains(where: { normalized.contains($0) })
            if isSpecific && reasons == 0 { specific += 1 }
            if reasons > 0 { suspicious += 1 }
        }
        return (lines.count, suspicious, specific, duplicate)
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive],
                     locale: Locale(identifier: "vi_VN"))
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

struct SeedingAnalyzerView: View {
    @State private var input = SeedingInput()
    @State private var result: SeedingResult?
    @State private var productURL = ""
    @State private var isAnalyzingURL = false
    @State private var urlStatus: String?
    @AppStorage("soigia.backendURL") private var backendURL = ""
    @AppStorage("soigia.freeAPIProvider") private var freeAPIProvider = "reefapi"
    @AppStorage("soigia.freeAPIKey") private var freeAPIKey = ""

    var body: some View {
        List {
            Section("Dán URL sản phẩm TikTok Shop") {
                TextField("https://vt.tiktok.com/... hoặc link sản phẩm", text: $productURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    Task { await analyzeFromURL() }
                } label: {
                    HStack {
                        Label(isAnalyzingURL ? "Đang lấy dữ liệu và phân tích…" : "Phân tích từ URL",
                              systemImage: "link.circle.fill")
                            .font(.headline)
                        if isAnalyzingURL { Spacer(); ProgressView() }
                    }
                }
                .disabled(isAnalyzingURL || productURL.trimmingCharacters(in: .whitespaces).isEmpty)
                if let urlStatus {
                    Text(urlStatus)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Picker("API miễn phí tích hợp sẵn", selection: $freeAPIProvider) {
                    Text("ReefAPI - 1.000 credit miễn phí").tag("reefapi")
                    Text("SocialCrawl - 100 credit miễn phí").tag("socialcrawl")
                }
                SecureField("Dán API key miễn phí của bạn vào đây (chỉ lưu trên máy này)", text: $freeAPIKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text(freeAPIProvider == "reefapi"
                     ? "Lấy key miễn phí tại reefapi.com, đăng ký bằng email, không cần thẻ. App gọi thẳng API từ điện thoại, không cần backend."
                     : "Lấy key miễn phí tại socialcrawl.dev, đăng ký không cần thẻ. App gọi thẳng API từ điện thoại, không cần backend.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Text("Chưa có key miễn phí thì app mới dùng backend bên dưới nếu bạn đã cấu hình.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                if backendURL.trimmingCharacters(in: .whitespaces).isEmpty {
                    TextField("URL backend, ví dụ https://.../soi-gia", text: $backendURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Soi seeding TikTok Shop", systemImage: "person.2.badge.gearshape.fill")
                        .font(.title3.bold())
                    Text("Nhập số liệu bạn nhìn thấy trên trang sản phẩm và dán mẫu review. App chấm độ thật của review, không khẳng định tuyệt đối từng người là seeding.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            }

            Section("Sản phẩm") {
                TextField("Tên sản phẩm hoặc dán link TikTok Shop", text: $input.productName)
                    .autocorrectionDisabled()
                intField("Lượt bán", value: $input.soldCount)
                intField("Tổng số review", value: $input.reviewCount)
                doubleField("Sao trung bình", value: $input.rating)
            }

            Section("Dấu hiệu trên trang review") {
                percentSlider("Review 5 sao", value: $input.fiveStarPercent)
                percentSlider("Review có ảnh/video", value: $input.photoVideoPercent)
                percentSlider("Tài khoản mới / không avatar", value: $input.newAccountPercent)
                percentSlider("Review trong 7 ngày gần nhất", value: $input.recentReviewPercent)
                Text("Ước lượng bằng cách lướt khoảng 50-100 review gần nhất. Không biết mục nào thì để 0.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            Section("Mẫu review") {
                TextEditor(text: $input.reviewsText)
                    .frame(minHeight: 170)
                Text("Mỗi review một dòng. Có thể ghi dạng: 5| Nội dung review. Dán càng nhiều mẫu, kết quả càng đáng tin.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Button("Điền dữ liệu mẫu để xem thử") {
                    fillSample()
                }
            }

            Section {
                Button {
                    result = SeedingEngine.analyze(input)
                } label: {
                    Label("Phân tích seeding hay người thật", systemImage: "magnifyingglass.circle.fill")
                        .font(.headline)
                }
            }

            if let result {
                Section("Kết quả") {
                    HStack(spacing: 18) {
                        scoreCircle(title: "Độ thật", value: result.authenticityScore, color: scoreColor(result.authenticityScore))
                        scoreCircle(title: "Nghi seeding", value: result.seedingRisk, color: scoreColor(100 - result.seedingRisk))
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Hạng \(gradeLetter(result.authenticityScore)) • \(result.verdict)")
                                .font(.headline)
                            if input.rating > 0 {
                                Text("Sao đã điều chỉnh: \(String(format: "%.1f", adjustedRating(result: result))) / 5")
                                    .font(.subheadline.bold())
                                    .foregroundColor(.blue)
                            }
                            Text(result.advice)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 6)

                    if result.sampleCount > 0 {
                        Text("Mẫu đã soi: \(result.sampleCount) review • đáng ngờ \(result.suspiciousSampleCount) • có trải nghiệm cụ thể \(result.specificSampleCount)")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }

                Section("Lý do chấm điểm") {
                    ForEach(result.flags) { flag in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: flag.isPositive ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                .foregroundColor(flag.isPositive ? .green : .orange)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(flag.title).font(.subheadline.bold())
                                Text(flag.detail).font(.footnote).foregroundColor(.secondary)
                            }
                            Spacer()
                            Text(flag.points > 0 ? "+\(flag.points)" : "\(flag.points)")
                                .font(.subheadline.bold())
                                .foregroundColor(flag.isPositive ? .green : .red)
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(
            LinearGradient(
                colors: [Color.white,
                         Color(red: 0.90, green: 0.96, blue: 1.00),
                         Color(red: 0.80, green: 0.91, blue: 1.00)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()
        )
        .tint(Color(red: 0.05, green: 0.45, blue: 0.95))
        .preferredColorScheme(.light)
        .navigationTitle("Soi Seeding")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func scoreCircle(title: String, value: Int, color: Color) -> some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().stroke(color.opacity(0.18), lineWidth: 8)
                Circle()
                    .trim(from: 0, to: CGFloat(value) / 100)
                    .stroke(color, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(value)")
                    .font(.headline.bold())
            }
            .frame(width: 64, height: 64)
            Text(title).font(.caption.bold())
        }
    }

    private func scoreColor(_ value: Int) -> Color {
        if value >= 80 { return .green }
        if value >= 65 { return .teal }
        if value >= 50 { return .orange }
        return .red
    }

    private func percentSlider(_ title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue))%")
                    .font(.subheadline.bold())
                    .foregroundColor(.secondary)
            }
            Slider(value: value, in: 0...100, step: 1)
        }
    }

    private func intField(_ title: String, value: Binding<Int>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("0", value: value, format: .number)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .frame(width: 130)
        }
    }

    private func doubleField(_ title: String, value: Binding<Double>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("0", value: value, format: .number)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .frame(width: 130)
        }
    }

    @MainActor
    private func analyzeFromURL() async {
        let link = productURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !freeAPIKey.trimmingCharacters(in: .whitespaces).isEmpty {
            await analyzeWithFreeAPI(link: link)
            return
        }
        let base = backendURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else {
            urlStatus = "Chưa có API key miễn phí. Đăng ký ReefAPI hoặc SocialCrawl để lấy key miễn phí rồi dán vào ô trên, hoặc nhập tay số liệu bên dưới."
            return
        }
        let endpointText = base.hasSuffix("/soi-gia")
            ? String(base.dropLast("/soi-gia".count)) + "/seeding/analyze"
            : base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/seeding/analyze"
        guard let endpoint = URL(string: endpointText) else {
            urlStatus = "URL backend không hợp lệ."
            return
        }
        isAnalyzingURL = true
        urlStatus = nil
        defer { isAnalyzingURL = false }
        do {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["url": link, "region": "VN", "reviewPages": 5])
            request.timeoutInterval = 60
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                urlStatus = "Backend không phản hồi đúng định dạng."
                return
            }
            if http.statusCode >= 400 {
                let message = (try? JSONDecoder().decode(SeedingAPIError.self, from: data))?.message
                urlStatus = message ?? "Backend lỗi HTTP \(http.statusCode). Kiểm tra API key dữ liệu TikTok Shop ở backend."
                return
            }
            let payload = try JSONDecoder().decode(SeedingAPIResponse.self, from: data)
            input.productName = payload.title ?? link
            input.soldCount = payload.soldCount ?? input.soldCount
            input.reviewCount = payload.reviewCount ?? input.reviewCount
            input.rating = payload.rating ?? input.rating
            input.fiveStarPercent = payload.fiveStarPercent ?? input.fiveStarPercent
            input.photoVideoPercent = payload.photoVideoPercent ?? input.photoVideoPercent
            input.newAccountPercent = payload.newAccountPercent ?? input.newAccountPercent
            input.recentReviewPercent = payload.recentReviewPercent ?? input.recentReviewPercent
            if let reviews = payload.reviews, !reviews.isEmpty {
                input.reviewsText = reviews.joined(separator: "\n")
            }
            result = SeedingEngine.analyze(input)
            let sampleText = payload.sampleReviewCount.map { " Đã soi \($0) review thật từ API." } ?? ""
            urlStatus = "Đã lấy dữ liệu từ \(payload.source ?? "API dữ liệu TikTok Shop").\(sampleText)"
        } catch {
            urlStatus = "Không phân tích được từ URL: \(error.localizedDescription)"
        }
    }


    @MainActor
    private func analyzeWithFreeAPI(link: String) async {
        isAnalyzingURL = true
        urlStatus = nil
        defer { isAnalyzingURL = false }
        do {
            let payload: SeedingAPIResponse
            if freeAPIProvider == "socialcrawl" {
                payload = try await FreeTikTokAPI.socialCrawl(url: link, apiKey: freeAPIKey)
            } else {
                payload = try await FreeTikTokAPI.reefAPI(url: link, apiKey: freeAPIKey)
            }
            input.productName = payload.title ?? link
            input.soldCount = payload.soldCount ?? input.soldCount
            input.reviewCount = payload.reviewCount ?? input.reviewCount
            input.rating = payload.rating ?? input.rating
            input.fiveStarPercent = payload.fiveStarPercent ?? input.fiveStarPercent
            input.photoVideoPercent = payload.photoVideoPercent ?? input.photoVideoPercent
            input.newAccountPercent = payload.newAccountPercent ?? input.newAccountPercent
            input.recentReviewPercent = payload.recentReviewPercent ?? input.recentReviewPercent
            if let reviews = payload.reviews, !reviews.isEmpty {
                input.reviewsText = reviews.joined(separator: "\n")
            }
            result = SeedingEngine.analyze(input)
            let sampleText = payload.sampleReviewCount.map { " Đã soi \($0) review thật từ API." } ?? ""
            urlStatus = "Đã lấy dữ liệu từ \(payload.source ?? "API miễn phí").\(sampleText)"
        } catch {
            urlStatus = "API miễn phí chưa trả dữ liệu: \(error.localizedDescription). Kiểm tra key, link sản phẩm Việt Nam, hoặc thử nhà cung cấp còn lại."
        }
    }


    private func gradeLetter(_ score: Int) -> String {
        if score >= 90 { return "A" }
        if score >= 80 { return "B" }
        if score >= 65 { return "C" }
        if score >= 50 { return "D" }
        return "F"
    }

    private func adjustedRating(result: SeedingResult) -> Double {
        let trust = Double(result.authenticityScore) / 100
        return min(5, max(1, input.rating * (0.55 + 0.45 * trust)))
    }

    private func fillSample() {
        input.productName = "Sản phẩm mẫu TikTok Shop"
        input.soldCount = 25000
        input.reviewCount = 1800
        input.rating = 4.9
        input.fiveStarPercent = 96
        input.photoVideoPercent = 8
        input.newAccountPercent = 45
        input.recentReviewPercent = 55
        input.reviewsText = """
        5| Sản phẩm tuyệt vời, ủng hộ shop dài dài
        5| Hàng đẹp giao nhanh, rất hài lòng
        5| Chưa dùng nhưng nhìn đẹp, cho 5 sao
        5| Sản phẩm tuyệt vời, ủng hộ shop dài dài
        5| Chất lượng vượt mong đợi, sẽ mua lại
        4| Dùng được 3 ngày, size hơi chật nhưng chất vải ổn
        5| Shop uy tín, đáng đồng tiền
        5| Mới nhận chưa test, đóng gói đẹp
        """
        result = nil
    }
}


struct SeedingAPIResponse: Decodable {
    let title: String?
    let shopName: String?
    let productId: String?
    let soldCount: Int?
    let reviewCount: Int?
    let rating: Double?
    let fiveStarPercent: Double?
    let photoVideoPercent: Double?
    let newAccountPercent: Double?
    let recentReviewPercent: Double?
    let reviews: [String]?
    let sampleReviewCount: Int?
    let source: String?
}

struct SeedingAPIError: Decodable {
    let error: String?
    let message: String?
}

// MARK: - API miễn phí gọi thẳng từ app (không cần backend)

enum FreeTikTokAPI {
    static func reefAPI(url: String, apiKey: String) async throws -> SeedingAPIResponse {
        let productId = try await resolveProductId(from: url)
        let json = try await postJSON(
            endpoint: "https://api.reefapi.com/tiktok-shop/v1/product_detail",
            apiKey: apiKey,
            body: ["product_id": productId, "market": "vn"]
        )
        return makeResponse(from: json, productId: productId, source: "ReefAPI miễn phí")
    }

    static func socialCrawl(url: String, apiKey: String) async throws -> SeedingAPIResponse {
        let productJSON = try await getJSON(
            endpoint: "https://www.socialcrawl.dev/v1/tiktokshop/product",
            apiKey: apiKey,
            query: ["url": url, "region": "VN"]
        )
        let reviewsJSON = try await getJSON(
            endpoint: "https://www.socialcrawl.dev/v1/tiktokshop/product/reviews",
            apiKey: apiKey,
            query: ["url": url, "region": "VN", "max_pages": "5", "label": "incentivized"]
        )
        var merged = productJSON
        if var dict = merged as? [String: Any] {
            dict["__reviews_payload"] = reviewsJSON
            merged = dict
        }
        return makeResponse(from: merged, productId: extractProductId(from: url), source: "SocialCrawl miễn phí")
    }

    // MARK: HTTP

    private static func postJSON(endpoint: String, apiKey: String, body: [String: Any]) async throws -> Any {
        guard let url = URL(string: endpoint) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey.trimmingCharacters(in: .whitespaces), forHTTPHeaderField: "x-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 60
        return try await perform(request)
    }

    private static func getJSON(endpoint: String, apiKey: String, query: [String: String]) async throws -> Any {
        var components = URLComponents(string: endpoint)
        components?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue(apiKey.trimmingCharacters(in: .whitespaces), forHTTPHeaderField: "x-api-key")
        request.timeoutInterval = 60
        return try await perform(request)
    }

    private static func perform(_ request: URLRequest) async throws -> Any {
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            let text = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "FreeTikTokAPI", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) \(String(text.prefix(160)))"])
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    private static func resolveProductId(from link: String) async throws -> String {
        if let id = extractProductId(from: link) { return id }
        guard let url = URL(string: link) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        let (_, response) = try await URLSession.shared.data(for: request)
        if let finalURL = response.url?.absoluteString, let id = extractProductId(from: finalURL) {
            return id
        }
        throw NSError(domain: "FreeTikTokAPI", code: 404,
                      userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy mã sản phẩm trong link. Hãy mở sản phẩm trong TikTok, bấm Chia sẻ rồi sao chép link đầy đủ."])
    }

    private static func extractProductId(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "(\\d{15,22})") else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let idRange = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[idRange])
    }

    // MARK: Chuẩn hóa JSON của nhiều nhà cung cấp

    private static func makeResponse(from json: Any, productId: String?, source: String) -> SeedingAPIResponse {
        let reviews = collectReviews(from: json)
        let distribution = findDistribution(from: json)
        let fiveStar = fiveStarPercent(distribution: distribution, reviews: reviews)
        let photoPercent = percent(reviews) { review in
            let images = review["images"] as? [Any] ?? review["photos"] as? [Any] ?? []
            return !images.isEmpty || review["image"] != nil || review["photo"] != nil || review["video"] != nil
        }
        let recentPercent = percent(reviews) { review in
            guard let ms = reviewTimeMs(review) else { return false }
            return Date().timeIntervalSince1970 * 1000 - ms <= 7 * 24 * 60 * 60 * 1000
        }
        let incentivizedPercent = percent(reviews) { review in
            if let flag = review["incentivized"] as? Bool, flag { return true }
            if let flag = review["is_incentivized"] as? Bool, flag { return true }
            if let labels = review["labels"] as? [String: Any],
               let incentivized = labels["incentivized"] as? [String: Any],
               let p = number(incentivized["p"]), p >= 0.5 { return true }
            if let computed = review["computed"] as? [String: Any],
               let labels = computed["labels"] as? [String: Any],
               let incentivized = labels["incentivized"] as? [String: Any],
               let p = number(incentivized["p"]), p >= 0.5 { return true }
            return false
        }

        return SeedingAPIResponse(
            title: firstString(in: json, keys: ["title", "product_name", "name"]),
            shopName: firstString(in: json, keys: ["seller_name", "shop_name", "shopName"]),
            productId: productId,
            soldCount: firstInt(in: json, keys: ["sold_count", "soldCount", "units_sold", "sold"]),
            reviewCount: firstInt(in: json, keys: ["review_count", "reviewCount", "total_reviews", "total"]),
            rating: firstDouble(in: json, keys: ["rating", "rating_score", "score", "average_rating"]),
            fiveStarPercent: fiveStar,
            photoVideoPercent: photoPercent,
            newAccountPercent: incentivizedPercent,
            recentReviewPercent: recentPercent,
            reviews: reviews.map { review in
                let star = number(review["rating"] ?? review["star"] ?? review["review_rating"])
                let text = String(describing: review["text"] ?? review["review_text"] ?? review["content"] ?? review["display_text"] ?? "")
                    .replacingOccurrences(of: "\n", with: " ")
                if let star { return "\(Int(star.rounded()))| \(text)" }
                return text
            }.filter { $0.count > 3 },
            sampleReviewCount: reviews.count,
            source: source
        )
    }

    private static func collectReviews(from json: Any) -> [[String: Any]] {
        var found: [[String: Any]] = []
        func walk(_ value: Any, key: String?) {
            if let dict = value as? [String: Any] {
                let hasText = dict["text"] != nil || dict["review_text"] != nil || dict["content"] != nil || dict["display_text"] != nil
                let hasRating = dict["rating"] != nil || dict["star"] != nil || dict["review_rating"] != nil
                if hasText && hasRating && key != nil {
                    found.append(dict)
                    return
                }
                for (childKey, child) in dict { walk(child, key: childKey) }
            } else if let array = value as? [Any] {
                for child in array { walk(child, key: key) }
            }
        }
        walk(json, key: nil)
        var seen = Set<String>()
        return found.filter { review in
            let key = String(describing: review["id"] ?? review["review_id"] ?? review["text"] ?? review["review_text"] ?? UUID().uuidString)
            if seen.contains(key) { return false }
            seen.insert(key)
            return true
        }
    }

    private static func findDistribution(from json: Any) -> [String: Any]? {
        if let dict = json as? [String: Any] {
            for key in ["rating_distribution", "star_distribution", "distribution", "histogram"] {
                if let value = dict[key] as? [String: Any] { return value }
            }
            for child in dict.values {
                if let value = findDistribution(from: child) { return value }
            }
        } else if let array = json as? [Any] {
            for child in array {
                if let value = findDistribution(from: child) { return value }
            }
        }
        return nil
    }

    private static func fiveStarPercent(distribution: [String: Any]?, reviews: [[String: Any]]) -> Double? {
        if let distribution {
            let five = number(distribution["5"] ?? distribution["five_star"] ?? distribution["five"]) ?? 0
            let total = ["1", "2", "3", "4", "5"].reduce(0.0) { $0 + (number(distribution[$1]) ?? 0) }
            if five > 0 && total > 0 { return five / total * 100 }
        }
        return percent(reviews) { (number($0["rating"] ?? $0["star"] ?? $0["review_rating"]) ?? 0) >= 5 }
    }

    private static func percent(_ reviews: [[String: Any]], where predicate: ([String: Any]) -> Bool) -> Double? {
        guard !reviews.isEmpty else { return nil }
        return Double(reviews.filter(predicate).count) / Double(reviews.count) * 100
    }

    private static func reviewTimeMs(_ review: [String: Any]) -> Double? {
        let raw = review["created_at"] ?? review["create_time"] ?? review["review_time_ms"] ?? review["timestamp"] ?? review["date"]
        if let value = number(raw) {
            return value < 10_000_000_000 ? value * 1000 : value
        }
        if let text = raw as? String {
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: text) { return date.timeIntervalSince1970 * 1000 }
        }
        return nil
    }

    private static func firstString(in json: Any, keys: [String]) -> String? {
        if let dict = json as? [String: Any] {
            for key in keys {
                if let value = dict[key] as? String, !value.isEmpty { return value }
            }
            for child in dict.values {
                if let value = firstString(in: child, keys: keys) { return value }
            }
        } else if let array = json as? [Any] {
            for child in array {
                if let value = firstString(in: child, keys: keys) { return value }
            }
        }
        return nil
    }

    private static func firstDouble(in json: Any, keys: [String]) -> Double? {
        if let dict = json as? [String: Any] {
            for key in keys {
                if let value = number(dict[key]), value > 0, value <= 5 || key.contains("sold") || key.contains("count") {
                    return value
                }
            }
            for child in dict.values {
                if let value = firstDouble(in: child, keys: keys) { return value }
            }
        } else if let array = json as? [Any] {
            for child in array {
                if let value = firstDouble(in: child, keys: keys) { return value }
            }
        }
        return nil
    }

    private static func firstInt(in json: Any, keys: [String]) -> Int? {
        guard let value = firstDouble(in: json, keys: keys) else { return nil }
        return Int(value.rounded())
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text.replacingOccurrences(of: ",", with: "")) }
        return nil
    }
}

// MARK: - Tổng hợp tính năng thị trường: sale ảo, hoàn tiền, lịch săn sale

struct MarketToolsView: View {
    @State private var currentPrice: Double = 0
    @State private var claimedOriginalPrice: Double = 0
    @State private var historyLowPrice: Double = 0
    @State private var historyHighPrice: Double = 0
    @State private var commissionPercent: Double = 10
    @State private var cashbackPercent: Double = 70

    private var fakeSaleVerdict: (title: String, detail: String, color: Color) {
        guard currentPrice > 0 else {
            return ("Nhập giá hiện tại", "Điền giá đang bán và giá gốc shop công bố để soi sale ảo.", .secondary)
        }
        if historyLowPrice > 0 && currentPrice <= historyLowPrice * 1.02 {
            return ("Deal thật, giá đang ở đáy", "Giá hiện tại ngang hoặc thấp hơn đáy lịch sử bạn nhập. Đây là thời điểm mua tốt.", .green)
        }
        if claimedOriginalPrice > 0 && historyHighPrice > 0 && claimedOriginalPrice > historyHighPrice * 1.3 {
            return ("Nghi sale ảo", "Giá gốc shop công bố cao hơn hẳn giá cao nhất trong lịch sử. Phần trăm giảm đang bị thổi phồng.", .red)
        }
        if historyLowPrice > 0 && currentPrice > historyLowPrice * 1.15 {
            return ("Nên chờ thêm", "Giá hiện tại cao hơn đáy lịch sử trên 15%. Đặt giá mục tiêu và chờ đợt sale lớn.", .orange)
        }
        return ("Giá tạm ổn", "Chưa thấy dấu hiệu sale ảo rõ ràng từ số liệu bạn nhập.", .blue)
    }

    private var estimatedCashback: Double {
        currentPrice * commissionPercent / 100 * cashbackPercent / 100
    }

    private var nextSaleEvents: [(name: String, date: Date)] {
        let calendar = Calendar.current
        let now = Date()
        var events: [(String, Date)] = []
        for monthOffset in 0...2 {
            guard let base = calendar.date(byAdding: .month, value: monthOffset, to: now) else { continue }
            let year = calendar.component(.year, from: base)
            let month = calendar.component(.month, from: base)
            let candidates: [(String, Int)] = [
                ("Ngày đôi \(month).\(month) - sale lớn nhất tháng", month),
                ("Sale giữa tháng 15.\(month)", 15),
                ("Sale cuối tháng 25.\(month) - ngày lương về", 25)
            ]
            for (name, day) in candidates {
                var components = DateComponents()
                components.year = year
                components.month = month
                components.day = day
                if let date = calendar.date(from: components), date >= calendar.startOfDay(for: now) {
                    events.append((name, date))
                }
            }
        }
        return Array(events.sorted { $0.1 < $1.1 }.prefix(5))
    }

    var body: some View {
        List {
            Section("Lịch săn sale sắp tới") {
                ForEach(nextSaleEvents, id: \.date) { event in
                    HStack {
                        Label(event.name, systemImage: "calendar.badge.clock")
                        Spacer()
                        Text(event.date.formatted(date: .abbreviated, time: .omitted))
                            .foregroundColor(.secondary)
                    }
                }
                Text("Ngày đôi và sale giữa/cuối tháng thường là lúc voucher Shopee và TikTok Shop mạnh nhất. Thêm sản phẩm vào danh sách theo dõi và đặt giá mục tiêu trước các mốc này.")
                    .font(.footnote).foregroundColor(.secondary)
            }

            Section("Soi sale ảo - mua hay chờ?") {
                moneyField("Giá đang bán", value: $currentPrice)
                moneyField("Giá gốc shop công bố", value: $claimedOriginalPrice)
                moneyField("Giá thấp nhất từng thấy", value: $historyLowPrice)
                moneyField("Giá cao nhất từng thấy", value: $historyHighPrice)
                VStack(alignment: .leading, spacing: 4) {
                    Text(fakeSaleVerdict.title)
                        .font(.headline)
                        .foregroundColor(fakeSaleVerdict.color)
                    Text(fakeSaleVerdict.detail)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            }

            Section("Ước tính hoàn tiền") {
                percentField("Hoa hồng tiếp thị liên kết", value: $commissionPercent)
                percentField("Tỷ lệ hoàn lại cho bạn", value: $cashbackPercent)
                HStack {
                    Text("Hoàn tiền ước tính")
                    Spacer()
                    Text(Format.money(estimatedCashback)).bold().foregroundColor(.blue)
                }
                HStack {
                    Text("Giá cuối sau hoàn tiền")
                    Spacer()
                    Text(Format.money(max(currentPrice - estimatedCashback, 0))).bold()
                }
                Text("Nhiều app hoàn tiền trả lại một phần hoa hồng tiếp thị liên kết khi bạn mua qua link của họ. Nhập tỷ lệ của app bạn dùng để so giá cuối thật sự.")
                    .font(.footnote).foregroundColor(.secondary)
            }

            Section("Thang điểm review A-F") {
                Text("A: review rất đáng tin • B: đáng tin • C: lẫn seeding • D: nghi seeding rõ • F: rủi ro cao. Điểm này hiện trong màn hình Soi Seeding cùng sao trung bình đã điều chỉnh sau khi loại review đáng ngờ.")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(
            LinearGradient(
                colors: [Color.white,
                         Color(red: 0.90, green: 0.96, blue: 1.00),
                         Color(red: 0.80, green: 0.91, blue: 1.00)],
                startPoint: .top, endPoint: .bottom
            )
            .ignoresSafeArea()
        )
        .tint(Color(red: 0.05, green: 0.45, blue: 0.95))
        .preferredColorScheme(.light)
        .navigationTitle("Săn Sale Thật")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func moneyField(_ title: String, value: Binding<Double>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("0", value: value, format: .number)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .frame(width: 140)
            Text("đ").foregroundColor(.secondary)
        }
    }

    private func percentField(_ title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(value.wrappedValue))%").bold().foregroundColor(.secondary)
            }
            Slider(value: value, in: 0...100, step: 1)
        }
    }
}
