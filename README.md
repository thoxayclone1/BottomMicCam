# BottomMicCam — Webcam & Mic Chân Sạc cho iPhone XS Max (iOS 17 + TrollStore)

Biến **iPhone XS Max bị hỏng mic trên/mic sau** (chỉ còn mic phía dưới cạnh chân sạc) thành **Webcam + Micro chuyên dụng cho máy tính Windows** để livestream chơi game, quay video trên **OBS Studio**, đồng thời nói chuyện trên **Discord / voice chat trong game**.

## Tính năng nổi bật

### Phía iPhone (`ios/`)
* **Khóa cứng Micro phía dưới chân sạc:** `AVCaptureSession` chỉ chạy **Video-Only** (tắt `automaticallyConfiguresApplicationAudioSession` và `usesApplicationAudioSession`), tách hoàn toàn âm thanh sang `AVAudioEngine` chuyên dụng, ép `AVAudioSession` chọn đúng `dataSource` có hướng **Bottom / Lower** ở chế độ **Mono 48 kHz** (không bị iOS tự ghép mảng stereo lôi mic hỏng vào).
* **Đầy đủ ống kính iPhone XS Max:** Cam Trước, Cam Sau 1x (Wide), Cam Sau 2x (Telephoto quang học).
* **Đầy đủ độ phân giải & FPS:** 720p30, 720p60, 1080p30, 1080p60, chỉnh bitrate H.264 từ 2–12 Mbps, nén phần cứng **VideoToolbox** trên chip A12 (mát máy, độ trễ cực thấp, không dùng B-frame).
* **Điều khiển quay chuyên nghiệp:** Chọn hướng quay (`Ngang - Sạc Phải`, `Ngang - Sạc Trái`, `Dọc`) để xoay cạnh chân sạc hướng thẳng về miệng; lật gương, khóa AF/AE, chạm lấy nét, bù sáng EV, zoom số, đèn Flash trợ sáng.
* **Chẩn đoán & tăng âm Micro:** Hiển thị danh sách micro vật lý thật của iPhone, thanh VU meter theo thời gian thực, chỉnh Gain (`-12 dB` đến `+24 dB`) kèm soft limiter chống rè khi hét lúc chơi game, chuyển chế độ `Raw (Measurement)` / `Chuẩn iOS`.
* **Chế độ Tắt màn hình OLED (OLED Blackout):** Tắt nền đen tuyền khi đang stream giúp iPhone XS Max cực mát, tiết kiệm pin và chống lưu ảnh (burn-in) khi live nhiều giờ. Chạm 2 lần để bật lại giao diện.

### Phía máy tính Windows (`pc-receiver/`)
* **Hỗ trợ cả Cáp USB Lightning lẫn Wi-Fi LAN:**
  * **USB Lightning:** Tích hợp sẵn giao thức `usbmuxd` viết thuần Python (không cần cài `iproxy`), vừa sạc pin vừa truyền siêu ổn định, không ảnh hưởng ping game online.
  * **Wi-Fi LAN:** Tự động quét tìm iPhone trong mạng LAN (UDP port `45889`) hoặc nhập IP thủ công.
* **Đầu ra Webcam ảo đa năng:**
  * **UnityCapture** *(Khuyên dùng)*: Xuất thành webcam Windows `Unity Video Capture` dùng được cùng lúc trong **OBS Studio, Discord, Zoom, Chrome...**
  * **OBS Virtual Camera:** Xuất thẳng vào driver OBS Virtual Camera.
  * **HTTP MJPEG nội bộ (`http://127.0.0.1:45890/`):** Không cần cài driver webcam ảo — dán thẳng vào **Browser Source** của OBS Studio là chạy ngay!
* **Đầu ra Micro ảo toàn Windows:** Truyền thẳng PCM 48 kHz sạch (nhân đôi Mono sang Stereo trái+phải đều nhau) vào **VB-Cable (`CABLE Input`)** → mọi ứng dụng trên Windows (**OBS Studio, Discord, Voice Chat trong game**) chọn **`CABLE Output`** làm Micro thật! Kèm thêm PC Gain & Noise Gate.
* **Điều khiển iPhone từ xa ngay trên màn hình PC:** Đổi cam, đổi 720p/1080p 30/60fps, chỉnh bitrate, chỉnh Gain mic, khóa AF/AE, tắt tiếng, bật/tắt OLED Blackout mà không cần đụng tay vào điện thoại.

---

## Bước 1: Build file `.ipa` miễn phí qua GitHub Actions & cài bằng TrollStore

1. Tạo một repository trên GitHub (khuyên dùng **Public** để miễn phí không giới hạn phút build macOS; nếu dùng Private vẫn có hạn mức miễn phí hàng tháng).
2. Push toàn bộ thư mục dự án này lên nhánh `main`:
   ```powershell
   git add .
   git commit -m "Initial BottomMicCam"
   git push -u origin main
   ```
3. Mở tab **Actions** trên GitHub → workflow **Build BottomMicCam IPA (TrollStore)** sẽ tự chạy trên máy chủ macOS khoảng 2–3 phút.
4. Khi chạy xong (dấu tích xanh), kéo xuống mục **Artifacts** và tải **`BottomMicCam-TrollStore-IPA`** (giải nén sẽ thấy file `BottomMicCam-TrollStore.ipa`).
5. Mở file `.ipa` trên iPhone XS Max → Chia sẻ sang **TrollStore** → bấm **Install** (cài vĩnh viễn, không bao giờ hết hạn).

---

## Bước 2: Cài đặt phần mềm hỗ trợ trên Windows (chỉ làm 1 lần)

| Phần mềm | Dùng để làm gì? | Bắt buộc? |
| :--- | :--- | :--- |
| **[VB-Cable](https://vb-audio.com/Cable/)** | Tạo Micro ảo (`CABLE Input` → `CABLE Output`) cho OBS + Discord + Game | **Có** (để dùng mic cho mọi app) |
| **[UnityCapture](https://github.com/schellingb/UnityCapture/releases)** | Tạo Webcam ảo `Unity Video Capture` cho OBS + Discord + mọi app (giải nén → chạy `Install/Install.bat` bằng quyền Administrator) | **Khuyên dùng** *(hoặc dùng HTTP Browser Source trong OBS)* |
| **[iTunes bản Desktop (.exe)](https://www.apple.com/itunes/download/win64)** | Cung cấp dịch vụ `Apple Mobile Device Service` cho kết nối **cáp USB Lightning** *(lưu ý: dùng bản `.exe` tải trực tiếp, không dùng bản Microsoft Store)* | Chỉ cần khi dùng **USB** (Wi-Fi không cần) |

> **Lưu ý sau khi cài VB-Cable:** Mở *Windows Sound Settings* và đảm bảo loa mặc định của Windows vẫn là tai nghe/loa thật của bạn (không để `CABLE Input` làm loa mặc định kẻo bị mất tiếng game!).

---

## Bước 3: Chạy BottomMicCam & nối vào OBS Studio / Discord

1. **Trên iPhone XS Max:** Mở app **BottomMicCam**, cấp quyền Camera + Micro + Mạng cục bộ. Kiểm tra góc trên bên phải có hiện `Bottom (Dưới)` màu xanh và thanh VU nhảy khi nói.
2. **Trên Windows:** Chạy đúp file `pc-receiver/run.bat` (lần đầu sẽ tự cài thư viện Python cần thiết).
3. Trong cửa sổ **BottomMicCam PC Receiver**:
   * Chọn **Cáp USB Lightning** (bấm *Quét USB* nếu cần) hoặc **Wi-Fi LAN** (tự điền IP) → bấm **Kết nối**.
   * Mục **1. Đầu ra Webcam ảo**: Chọn `UnityCapture` (hoặc `Chỉ HTTP OBS`).
   * Mục **2. Đầu ra Micro ảo**: Chọn `★ CABLE Input (VB-Audio Virtual Cable)`.
4. **Trong OBS Studio:**
   * **Thêm Webcam:** Bấm `+` → *Video Capture Device* → chọn **`Unity Video Capture`** *(hoặc nếu không cài UnityCapture: bấm `+` → Browser → dán `http://127.0.0.1:45890/`, đặt kích thước 1280×720 hoặc 1920×1080)*.
   * **Thêm Micro:** Bấm `+` → *Audio Input Capture* → chọn **`CABLE Output (VB-Audio Virtual Cable)`**.
   * **Mẹo lọc tiếng gõ phím/quạt PC siêu sạch trong OBS:** Chuột phải nguồn Mic trong OBS → *Filters* → thêm:
     1. **Noise Suppression** → chọn phương thức **RNNoise (good quality)**.
     2. **Compressor** (Ratio 3:1, Threshold -18 dB) giúp giọng nói đều, không quá to khi hét và không quá nhỏ khi thì thầm.
5. **Trong Discord / Game Voice Chat:**
   * **Input Device (Micro):** Chọn **`CABLE Output (VB-Audio Virtual Cable)`**.
   * **Camera (nếu bật cam Discord):** Chọn **`Unity Video Capture`**.

---

## Mẹo dùng iPhone XS Max livestream nhiều giờ không nóng máy

* **Xoay chân sạc hướng về miệng:** Mic chân sạc của XS Max nằm ở cụm lỗ bên **trái** cổng Lightning (nhìn từ mặt trước). Khi kẹp ngang trên chân đế, xoay đầu cổng sạc hướng gần về phía bạn rồi bấm **`Sạc Trái`** hoặc **`Sạc Phải`** để lật hình cho đúng chiều; nhớ đừng để ngàm kẹp che lỗ mic.
* **Bật chế độ `Tắt màn hình OLED`** (nút mặt trăng trên iPhone hoặc bấm ngay trên PC Receiver) sau khi đã căn xong góc quay.
* **Tháo ốp lưng** và chọn **720p 60fps (4–6 Mbps)** hoặc **1080p 30fps (5–6 Mbps)** — góc cam nhỏ khi livestream game 720p60 vừa siêu mượt vừa giữ chip A12 luôn mát.
