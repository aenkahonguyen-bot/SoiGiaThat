# Soi Giá Thật

App iOS tự làm để so sánh một sản phẩm giữa Shopee và TikTok Shop theo:

- Giá cuối: giá bán + phí ship - voucher
- Lượt bán
- Số sao và số lượng đánh giá
- Độ uy tín shop: Mall/Official, tuổi shop, điểm shop, tỉ lệ phản hồi
- Lọc đánh giá mẫu: trùng lặp, đổi quà/lấy xu, văn mẫu, chưa dùng đã khen, lặp chữ, quá ngắn
- Điểm tổng: 70% độ tin cậy + 30% lợi thế giá

## Vì sao bản MVP nhập/dán dữ liệu?

Shopee và TikTok Shop không mở API công khai cho cá nhân quét toàn bộ sản phẩm,
lượt bán và review của mọi shop. API chính thức chủ yếu dành cho seller/partner
được cấp quyền và dữ liệu của shop đã ủy quyền. Vì vậy bản đầu không cào web,
không dùng endpoint nội bộ bị reverse-engineer và không bắt đăng nhập tài khoản sàn.

Người dùng dán link, nhập các số đang nhìn thấy trên trang sản phẩm và dán mẫu
review. Cách này chạy được ngay, miễn phí và không làm khóa tài khoản.

## Lộ trình nâng cấp

### V1 - MVP hiện tại
- Thêm/sửa/xóa sản phẩm Shopee và TikTok Shop
- Tự nhận diện sàn từ link
- Xếp hạng nên mua
- Chấm điểm và gắn cờ review
- Lưu dữ liệu trên máy

### V2 - Đã nâng cấp
- OCR ảnh chụp màn hình để tự điền giá, lượt bán, sao, số review và Mall
- Nhóm so sánh: chỉ so lợi thế giá giữa các sản phẩm cùng nhóm
- Lịch sử giá cuối và biểu đồ cột, cột rẻ nhất màu xanh
- Giá mục tiêu và huy hiệu khi đạt giá
- Tìm kiếm, lọc theo sàn, sắp xếp theo điểm/giá/tin cậy/lượt bán
- Review: phát hiện gần trùng, sao cao nhưng chữ chê, gom lỗi lặp theo nhóm
- Xuất/nhập dữ liệu JSON
- Gọi backend dữ liệu của riêng bạn bằng HTTPS POST {url, platform}
- Màn hình Phân tích so sánh giá: chọn 2 lựa chọn đối đầu, kết luận nơi rẻ hơn
  bao nhiêu tiền và bao nhiêu %, biểu đồ giá quy đổi, bảng thắng/thua từng
  tiêu chí, giá hiệu dụng theo độ tin cậy và chi phí cho mỗi điểm tin cậy
- Quy cách sản phẩm (cái/ml/g/kg) để so giá mỗi đơn vị, không so lệch lốc lớn
  với chai lẻ

### V3.1 - Soi seeding TikTok Shop
- Màn hình riêng phân tích review là seeding hay người thật mua
- Chấm Độ thật của review và mức Nghi seeding từ 0 đến 100, kèm lý do từng dấu hiệu
- Soi tỷ lệ 5 sao, ảnh/video thật, tài khoản mới, review dồn cục 7 ngày, tỷ lệ review trên lượt bán
- Dán mẫu review để phát hiện trùng lặp, văn mẫu, chưa dùng đã khen, sao cao nhưng chữ chê và review có trải nghiệm cụ thể
- Có dữ liệu mẫu để xem thử cách chấm điểm

### V3.2 - Dán URL phân tích seeding
- Màn hình Soi Seeding có ô dán URL sản phẩm TikTok Shop ở trên cùng
- Bấm Phân tích từ URL: backend resolve link, lấy lượt bán, sao, phân bố sao và tối đa 5 trang review thật qua API dữ liệu TikTok Shop, tự điền số liệu và chấm điểm ngay
- Cần backend đã deploy và cấu hình secret TIKTOK_DATA_API_KEY; chưa có backend thì vẫn nhập tay như cũ

### V2.5 - Tiếp theo
- Share Extension: chia sẻ link từ Shopee/TikTok vào app
- Thông báo đẩy khi backend phát hiện giá giảm

### V3 - Canh giá liên tục 24/7
- Backend Cloudflare Worker trong thư mục `backend/`, cron mỗi 15 phút
- Đồng bộ danh sách theo dõi và giá mục tiêu lên backend
- Cache 10 phút, lịch sử giá trên D1, cảnh báo webhook/APNs
- App tự làm mới 5/15/30/60 phút khi đang mở, kéo xuống để cập nhật ngay
- Background App Refresh của iOS làm lớp bổ sung
- Thẻ sản phẩm hiện giá tăng/giảm và thời điểm kiểm tra gần nhất

### V4 - Tự động bằng nguồn dữ liệu hợp lệ
- Đăng ký Shopee Affiliate / TikTok Shop Affiliate nếu đủ điều kiện
- Hoặc dùng API dữ liệu bên thứ ba có giấy phép, đặt API key ở backend riêng
- Backend chuẩn hóa dữ liệu về một định dạng chung cho app
- Không đưa API key bí mật vào IPA

## Công thức điểm

Độ tin cậy:
- Review sạch: 40%
- Shop: 25%
- Sao đánh giá, có giảm độ tin cậy khi ít review: 20%
- Lượt bán theo thang logarit: 15%

Điểm tổng:
- Độ tin cậy: 70%
- Lợi thế giá so với nơi rẻ nhất: 30%

## Định dạng JSON backend trả về

```json
{
  "title": "Tên sản phẩm",
  "price": 299000,
  "shippingFee": 0,
  "voucher": 30000,
  "soldCount": 12000,
  "rating": 4.8,
  "reviewCount": 3200,
  "shopName": "Tên shop",
  "isMall": true,
  "shopAgeMonths": 36,
  "shopRating": 4.9,
  "responseRate": 98,
  "reviews": ["5| Pin dùng khoảng 5 giờ", "1| Hàng khác hình"]
}
```

Mọi trường đều tùy chọn. Backend giữ API key của nguồn dữ liệu hợp lệ,
app không chứa khóa bí mật.

## Build IPA

Push code lên GitHub, workflow `.github/workflows/build-ipa.yml` dùng
`macos-latest` để build IPA chưa ký. Tải artifact `SoiGia-unsigned-ipa`
trong tab Actions rồi ký/cài bằng công cụ bạn đang dùng.
