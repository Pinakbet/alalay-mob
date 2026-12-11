# ALALAY Mobile (`alalay-mob`)

Mobile application for **ALALAY**, a guided care and medication-support system built for caregivers and patients. Built in Flutter as part of a capstone project covering mobile, web, and IoT/hardware components.

## Role & Collaboration

Built with a capstone partner:
* **My Role (Frontend):** Worked on the Flutter mobile frontend, including the dual-role experience (**Caregiver** and **Patient**), dashboards, request status timelines, voice recording/playback UI, QR screens, inventory views, and call screens.
* **Partner's Role (Backend Functionalities):** Handled the backend functionalities, including server endpoints (`api_login.php`, `api_request_account.php`, `api_sync.php`) and backend synchronization across the app, web/hardware components, and dispenser workflows.

## Key Features

### Patient Experience
* **Role & Account Flow:** Role selection (Caregiver vs. Patient), sign-in, and account request screens.
* **Quick & Custom Requests:** One-tap care request cards (e.g., Water, Food, Medicine, Bathroom) plus support for adding custom request labels/icons and removing items.
* **Voice Messages:** Record, preview, and send audio clips (`record`, `audioplayers`, `path_provider`).
* **Request Status Timeline:** Tracks request progress (*Request Sent*, *Received*, *Accepted*, *Completed*), allows cancelling active requests, and supports calling a linked caregiver.
* **Medication Countdown & QR:** Displays scheduled medication countdowns/alarms and a **My Medicine QR** screen (`qr_flutter`) for caregiver scanning at dose time.
* **Activity History & Profile:** View past requests/events and manage profile details and profile photos (`image_picker`).

### Caregiver Experience
* **Multi-Patient Support & Alerts:** Switch between linked patients, view incoming request alerts, and receive notifications/alarms (`flutter_local_notifications`, `audioplayers`) for due doses and empty dispenser compartments.
* **Medication Schedules & QR Dispensing:** Create medication schedules (time, medicine name, tablet count, and dispenser compartment 1 or 2), scan dispenser QR codes (`mobile_scanner`), monitor dispense progress, or trigger manual compartment dispenses.
* **Inventory & Medicine Tags:** Track stock quantities, low-stock thresholds, and compartment assignments; generate printable medicine QR tags and scan tags to verify records, add stock, or request refills.
* **Voice Calling:** Answer, decline, mute, toggle speaker, and manage voice calls (`flutter_webrtc`, `permission_handler`).

## Tech Stack & Packages

* **Framework & Language:** Flutter, Dart
* **Networking & Sync:** `http` communicating with backend PHP endpoints (`api_login.php`, `api_request_account.php`, `api_sync.php`)
* **Media, Audio & Voice:** `audioplayers`, `record`, `flutter_webrtc`, `image_picker`, `path_provider`
* **Notifications & Permissions:** `flutter_local_notifications`, `permission_handler`
* **QR Codes:** `qr_flutter`, `mobile_scanner`

## Project Structure Note

* This repository contains the Flutter mobile application source code (`lib/` / Dart implementation), while backend APIs, web components, and dispenser hardware firmware belong to their respective parts of the capstone system.
* Before running or sharing, ensure local assets (such as `assets/logo.png`, `assets/health.png`, `assets/profile.png`, and `assets/sounds/freesound_community-beep-beep-43875.mp3`) are configured in `pubspec.yaml` and that no sensitive credentials or environment values are committed.

## Getting Started

1. Ensure the Flutter SDK is installed and configured.
2. Open the project folder and install dependencies:
   ```bash
   flutter pub get