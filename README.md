# Luminol iOS

Ultra-low-power iOS companion app for **[Luminol](https://github.com/LumiMod/Luminol)** (`geotag.s5p`) on **Panasonic LUMIX DC-S5** (`MC801` V2.90).

Synchronizes GPS coordinates and camera clock/timezone over **Bluetooth Low Energy (BLE)** directly into the DC-S5 native EXIF GPS double buffer (both **JPEG** and **RAW/RW2**, with native LCD/EVF GPS icon) and native RTC/DST/EXIF `OffsetTime`.

---

## Highlights

- **Zero GPS drain while camera is off**: iPhone `CLLocationManager` is completely stopped whenever the camera disconnects or powers off.
- **Background auto-reconnect with screen locked**: Uses `CBCentralManager` State Preservation & Restoration (`CBCentralManagerOptionRestoreIdentifierKey`) and zero-scan pending `connect(peripheral)` against the DC-S5's fixed Public BD_ADDR.
- **Adaptive low-power sync & ≤3-min heartbeat**: Three presets (`Eco` 25 m / ≥10 s / 120 s heartbeat, `Balanced` 10 m / ≥5 s / 90 s heartbeat, `High Freq` 5 m / ≥3 s / 60 s heartbeat) send a coordinate heartbeat at least every 3 minutes while connected (keeping the BLE link alive and the camera's status arrow green), while the camera retains the latest valid EXIF fix since boot until a newer location arrives, explicit clear, or power-off.
- **Low-power BLE link**: Works with `geotag.s5p` L2CAP Connection Parameter Update (`300–400 ms`, Slave Latency `3`, Apple Accessory Design Guidelines compliant) and keeps camera Wi-Fi completely off.
- **Clean two-tab UI + Debug Mode**: **Sync** tab (camera status, last GPS/clock sync time, coordinates, EXIF state, quick actions, and power/auto-sync toggles) and **Settings** tab (saved camera, location permissions, EN/ZH language picker, and an optional **Debug Mode** switch for full BLE/GATT/GPS diagnostics and copyable millisecond logs).

---

## Quick Start (Xcode on macOS)

1. Open `Luminol.xcodeproj` in Xcode (Xcode 15+, iOS 16.0+ deployment target).
2. Select the **Luminol** target → **Signing & Capabilities** → select your Apple Developer **Team** (and update the **Bundle Identifier** if needed).
3. Run unit tests (`Cmd+U`) to verify `GeotagProtocolTests` byte-level parity with DC-S5 `geotag.s5p`.
4. Build & run on a physical iPhone (BLE & GPS require real hardware).
5. Grant **Bluetooth** and **Location → Always** permissions (required so iOS can start GPS when the camera wakes the app while locked).
6. On your DC-S5 (running `S5___V29_DEVKIT_NET.bin` + `geotag.s5p`, stock camera Bluetooth **OFF**):
   - Open **Luminol → GPS Sync (GPS同步) → GPS Sync ON**.
   - In the iOS app, tap **Pair** and select `Luminol-S5-XXXX` (pair inside the app — custom BLE GATT peripherals do not appear in iOS Settings → Bluetooth).
   - Leave the app suspended in the background (do not force-swipe it away) so iOS automatically reconnects every time the camera powers on.

---

## BLE GATT Wire Protocol (v1)

All writes fit in a single 20-byte BLE 4.0 ATT PDU (zero fragmentation). The 128-bit Service UUID is placed inside the 31-byte `ADV_IND` primary packet for iOS background restoration.

| Role | UUID | Properties | Payload (LE) |
| :--- | :--- | :--- | :--- |
| **Service** | `7C4E0001-5A3B-4D9E-9F1A-6C8D2B4E0001` | Primary | Advertised in `ADV_IND` |
| **`GPS_FIX_WR`** | `7C4E0002-5A3B-4D9E-9F1A-6C8D2B4E0001` | `Write Without Response`, `Write` | **16 B**: `u32 gps_epoch_sec` (since `1980-01-06 UTC`), `i32 lat_1e7`, `i32 lon_1e7`, `i16 alt_m`, `u8 status` (`'A'` valid / `'V'` clear), `u8 pad` |
| **`TIME_SYNC_WR`** | `7C4E0003-5A3B-4D9E-9F1A-6C8D2B4E0001` | `Write`, `Write Without Response` | **10 B**: `u16 utc_year`, `u8 mo`, `u8 day`, `u8 hr`, `u8 min`, `u8 sec`, `i16 std_tz_min`, `u8 dst` |
| **`CAM_STATUS`** | `7C4E0004-5A3B-4D9E-9F1A-6C8D2B4E0001` | `Read`, `Notify` | **8 B**: `u8 proto_ver (1)`, `u8 flags`, `u8 cmd` (`0=INFO`, `1=NEED_FIX`, `2=NEED_TIME`, `3=TIME_ACK`), `u8 age_div2`, `u16 gps_rx_cnt`, `u16 clk_sync_cnt` |

## License

**MIT + NO CLAUDE License (MITNC-1.0)** (`SPDX-License-Identifier: LicenseRef-MITNC-1.0`) — see [`LICENSE`](LICENSE). Based on [`the-shop/mitnc`](https://github.com/the-shop/mitnc).
