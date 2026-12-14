# Backend canh giá 24/7

Backend này là phần chạy liên tục. App iPhone không thể tự chạy nền 24/7,
nhưng Cloudflare Worker có Cron Trigger kiểm tra giá mỗi 15 phút kể cả khi
bạn đóng app, tắt máy hoặc mất mạng.

## Kiến trúc

```text
Shopee/TikTok Shop
        |
API affiliate chính thức hoặc API dữ liệu có giấy phép
        |
Cloudflare Worker + D1 (cron 15 phút, cache, lịch sử giá, cảnh báo)
        |
App Soi Giá Thật (so sánh, chấm điểm, thông báo)
```

Backend không cào Shopee/TikTok, không dùng endpoint nội bộ bị
reverse-engineer và không đăng nhập tài khoản sàn của người dùng.

## Deploy

1. Cài Wrangler và đăng nhập Cloudflare.
2. Tạo D1:

   ```bash
   npx wrangler d1 create soigia-db
   ```

3. Dán `database_id` vừa tạo vào `wrangler.toml`.
4. Tạo bảng:

   ```bash
   npx wrangler d1 execute soigia-db --remote --file=schema.sql
   ```

5. Cấu hình nguồn dữ liệu hợp lệ:

   ```bash
   npx wrangler secret put DATA_PROVIDER_API_KEY
   npx wrangler secret put CRON_SECRET
   ```

   Đặt `DATA_PROVIDER_URL` trong phần `[vars]` của `wrangler.toml` hoặc
   trong dashboard Cloudflare. Provider nhận `POST {url, platform}` và trả
   JSON giá/lượt bán/review theo định dạng trong README chính.

6. Deploy:

   ```bash
   npx wrangler deploy
   ```

7. Trong app, dán URL backend dạng:

   ```text
   https://soigia-backend.<tai-khoan>.workers.dev/soi-gia
   ```

8. Bấm **Đồng bộ danh sách để backend canh 24/7**.

## Soi seeding từ URL TikTok Shop

Endpoint `POST /seeding/analyze` nhận `{url, region: "VN", reviewPages: 5}`.
Backend resolve link chia sẻ thành product_id, lấy chi tiết sản phẩm và tối đa
10 trang review qua API dữ liệu TikTok Shop bên thứ ba, rồi tính tỷ lệ 5 sao,
ảnh/video thật, tài khoản đáng ngờ và review dồn cục 7 ngày.

API chính thức của TikTok Shop chỉ đọc shop đã ủy quyền; Research API chỉ dành
cho nghiên cứu học thuật và sản phẩm EU. Vì vậy muốn dán URL bất kỳ và phân tích
ngay cần API dữ liệu công khai bên thứ ba. Mặc định backend gọi Scavio
(`https://api.scavio.dev`), có gói dùng thử miễn phí và hỗ trợ vùng VN cho chi
tiết sản phẩm. Cấu hình:

```bash
npx wrangler secret put TIKTOK_DATA_API_KEY
```

Tùy chọn đổi nhà cung cấp bằng biến `TIKTOK_DATA_API_BASE` nếu API tương thích
các endpoint resolve/product/reviews. API key chỉ nằm ở backend.

## Cảnh báo

- Nếu đặt `WEBHOOK_URL`, backend gửi cảnh báo giá giảm/đạt mục tiêu tới
  webhook đó, dùng được cho Telegram/Discord/Zalo OA qua dịch vụ trung gian.
- Push trực tiếp tới iPhone cần APNs Auth Key của Apple Developer và bản app
  được ký đúng entitlement. Đặt các secret `APNS_KEY_ID`, `APNS_TEAM_ID`,
  `APNS_PRIVATE_KEY`. IPA chưa ký hoặc ký bằng chứng chỉ cá nhân giới hạn
  có thể không nhận được push.
- Khi app đang mở, app tự làm mới theo chu kỳ bạn chọn và báo giá giảm bằng
  thông báo nội bộ. Kéo xuống danh sách để cập nhật ngay.

## Giới hạn thật

- Cron 15 phút là mức cân bằng giữa độ tươi dữ liệu, hạn mức miễn phí và
  giới hạn của nhà cung cấp dữ liệu. Muốn nhanh hơn cần gói trả phí và
  kiểm tra điều khoản của provider.
- Không có nguồn dữ liệu hợp lệ thì backend trả lỗi
  `provider_not_configured`, thay vì âm thầm cào sàn.
