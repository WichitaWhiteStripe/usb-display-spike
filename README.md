# USB display spike

Feasibility spike: use an old iPad (iOS 12) as a USB second screen for Windows.

- `ios/`: minimal iOS 12 app. Listens on TCP 27100 (reached over USB via usbmux), draws a cursor dot every vsync, echoes pings, counts throughput, hardware-decodes H.264.
- `pc/spike.py`: Windows client (stdlib only). Connects through Apple Mobile Device Service (usbmux, 127.0.0.1:27015).
- `.github/workflows/build-ios.yml`: builds an unsigned IPA on GitHub Actions (sign/sideload it yourself).

Throwaway code for measurements only.
