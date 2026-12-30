# Kênh Bé Xem (v26) — Ứng dụng iPad cho TrollStore

Ứng dụng iPad độc lập bọc giao diện **Kênh Bé Xem v26** trong `WKWebView` toàn màn hình tuyệt đối, tích hợp sẵn bộ chặn quảng cáo YouTube 2 lớp, cài đặt vĩnh viễn bằng **TrollStore** (không cần gia hạn 7 ngày, không cần Cốc Cốc, không cần AdGuard).

## Tính năng nổi bật
- **Toàn màn hình 100% thật sự:** Ẩn thanh trạng thái, tự ẩn thanh Home, hạn chế vuốt mép thoát nhầm, không có thanh địa chỉ/công cụ trình duyệt ngay cả khi hết giờ hiện bảng mã PIN.
- **Chặn quảng cáo YouTube 2 lớp tích hợp sẵn:**
  - Lớp 1 (`WKContentRuleList`): Chặn tên miền quảng cáo/theo dõi và ẩn overlay quảng cáo ở tầng WebKit.
  - Lớp 2 (`WKUserScript`): Lọc sạch dữ liệu quảng cáo trong phản hồi YouTube và tự động tua/bỏ qua dự phòng nếu có quảng cáo lọt qua.
- **Giữ đầy đủ 100% tính năng v26:**
  - Bố cục trình phát kiểu YouTube (video chính + cột danh sách cuộn dọc bên cạnh ở màn ngang, bên dưới ở màn dọc, có nút ☰ thu gọn).
  - Thanh Timer đỏ đếm ngược + khóa mã PIN Bố Mẹ.
  - Tải & lưu video offline MP4 ngay trên máy kèm chọn khung hình thumbnail mượt trên iPadOS 16.
  - Giữ màn hình iPad không tự tắt khi video đang phát.
  - Xuất sao lưu `.json` qua bảng Chia sẻ gốc của iPadOS & dán link trực tiếp từ bộ nhớ tạm.

## Cách build file `.ipa` miễn phí bằng GitHub Actions (không cần máy Mac)
1. Tạo một repository mới trên [GitHub](https://github.com/new) (để **Public** để dùng miễn phí không giới hạn phút máy chủ Mac; hoặc Private vẫn có phút miễn phí hàng tháng).
2. Tải toàn bộ thư mục này (giữ nguyên cả thư mục ẩn `.github/workflows/build-ipa.yml`) lên nhánh `main` của repository.
3. Vào tab **Actions** trên GitHub → workflow **Build iPad IPA (TrollStore)** sẽ tự chạy (~2–3 phút).
4. Khi chạy xong (dấu tích xanh ✅):
   - Mở tab **Releases** ngay trên Safari của iPad → chạm tải trực tiếp **`KenhBeXem-v26.ipa`** → chọn **Chia sẻ → TrollStore** để cài vĩnh viễn.
   - *(Hoặc tải từ mục Artifacts trong tab Actions rồi giải nén `.zip` lấy `.ipa`.)*

## Chuyển dữ liệu từ bản web v25/v26 (Cốc Cốc) sang App iPad
- Trong Cốc Cốc: mở mục **Bố Mẹ → Sao lưu & Khôi phục → Xuất sao lưu (.json)**.
- Mở app **Kênh Bé Xem** mới cài → vào **Bố Mẹ → Nhập sao lưu (.json)** để khôi phục toàn bộ danh sách video YouTube, kênh và hẹn giờ.
- Các video offline trên máy cần nạp lại 1 lần vào mục **📁 Từ máy** trong app mới (dữ liệu sẽ được lưu bền vững trong bộ nhớ riêng của app).
