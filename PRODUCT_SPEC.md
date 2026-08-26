# MobileSSH: Mosh-Centric Product Specification (v1.1)

## 1. Product Vision
MobileSSH is a specialized terminal client for iOS/iPadOS designed for high-latency, mobile environments. It prioritizes connection durability through the **Mosh (Mobile Shell)** protocol and aims for "Desktop-Class" terminal fidelity.

---

## 2. Core Feature Pillars

### A. Mosh (Mobile Shell) Integration (Primary Focus)
*   **Roaming Support:** Automatic handover when switching between Wi-Fi and Cellular.
*   **Predictive Echo:** Low-latency typing experience via local predictive echoing.
*   **UDP-Based Transport:** Optimized for high-packet-loss environments.
*   **Status Indicators:** Visual feedback for session synchronization and RTT (latency).

### B. Professional Terminal Fidelity & UI/UX
*   **Perfect Grid Alignment:** Resolve coordinate system mismatches to ensure the logical terminal grid (rows/cols) perfectly matches physical pixel rendering, eliminating "ghosting" and text overlap.
*   **Reliable Buffer Management:** Native handling of alternate screen buffers (`smcup`/`rmcup`) for stable `vim`, `tmux`, and `htop` sessions.
*   **Cohesive Visual Identity:** Unified dark-mode aesthetic. The header bar, terminal, and keyboard toolbar must blend seamlessly to avoid the "light header on dark terminal" visual break.
*   **Device-Native Padding:** Implementation of internal horizontal and vertical insets (8-12pt) to ensure text isn't pinned to the device's rounded corners or obscured by the Dynamic Island.

### C. Advanced Input System
*   **Persistent Keyboard Toolbar:** A reliable, high-contrast accessory view for the iOS keyboard containing critical special keys (Esc, Tab, Ctrl, Alt, Pipe, and Arrow Keys).
*   **Physical Keyboard Mapping:** Support for iPad Magic Keyboard, including mapping Command/Option keys to Meta/Alt for terminal shortcuts.

### D. Multi-Session Management
*   **Background Persistence:** Mosh sessions remain active in the background without requiring continuous TCP keep-alives.
*   **Session Switcher:** A simple interface to jump between multiple active sessions without disconnecting.

---

## 3. Identified UI/UX Deficit Fixes (Immediate Priority)

| Feature | Current Issue | Required Change |
| :--- | :--- | :--- |
| **Keyboard Toolbar** | Missing or unreliable in current prototype. | Audit `TerminalKeyboardProxy` to ensure `inputAccessoryView` is reliably tethered to the keyboard session. |
| **Layout Insets** | Text is pinned to the left edge (0pt padding). | Add 10pt horizontal padding to `SSHTerminalView` for readability on modern iPhones. |
| **Visual Theme** | Light/Translucent header on a black terminal. | Force a unified "True Black" theme across the Header, Terminal, and Status Bar. |
| **Safe Area** | Header text obscured by Dynamic Island. | Adjust `headerBar` height and label alignment to respect `safeAreaLayoutGuide` more conservatively. |

---

## 4. Technical Requirements & Implementation

### 4.1 Networking
*   **Mosh Bridge:** Integration of `mosh-client` (C++) via a Swift-compatible wrapper.
*   **UDP Transport:** Implementation of UDP socket management for mobile roaming.
*   **NWPathMonitor:** Use to proactively trigger Mosh synchronization during network transitions (Wi-Fi to LTE).

### 4.2 Terminal Engine (SwiftTerm)
*   **State-Based Rendering:** Shift from raw byte-stream rendering to state-synchronization based updates to fix "ghosting" artifacts.
*   **Haptic Feedback:** Trigger system haptics on terminal "Bell" signals.

---

## 5. Roadmap

### Phase 1: Core Reliability & Visual Polish
- [ ] **[Fix]** Implement 10pt horizontal padding and fix grid-alignment rendering.
- [ ] **[Fix]** Resolve Keyboard Toolbar visibility issues.
- [ ] **[UI]** Apply unified Dark Theme across the entire application.
- [ ] **[Mosh]** Integrate C++ `mosh-client` bridge and UDP transport.

### Phase 2: Mobility & UX Enhancement
- [ ] Implement Mosh predictive echo logic.
- [ ] Add Mosh session roaming (IP handover).
- [ ] Add Latency/Sync HUD (Heads-Up Display).
- [ ] Implement Session Switcher for multiple active hosts.
