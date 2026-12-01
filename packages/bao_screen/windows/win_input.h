#ifndef BAO_SCREEN_WINDOWS_WIN_INPUT_H_
#define BAO_SCREEN_WINDOWS_WIN_INPUT_H_

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include "dxgi_capture.h"

namespace bao_screen {

// Tag written into INPUT.mi.dwExtraInfo / INPUT.ki.dwExtraInfo on every
// BaoCode-injected event so the low-level local input monitor can distinguish
// our synthetic input from physical user input. Keep it 32-bit because Windows
// truncates mouse SendInput dwExtraInfo to the low 32 bits in WH_MOUSE_LL.
inline constexpr uintptr_t kBaoInjectExtraInfo =
    static_cast<uintptr_t>(0x42414F31UL);

class WinInputInjector {
 public:
  WinInputInjector() = default;

  // Injects a remote input event. When |local_yielding| is true (local user
  // recently moved the mouse or pressed a key), active pointer/keyboard input
  // is suppressed so BaoCode never fights the local user, while key-up events
  // are still allowed through and any held remote mouse buttons are released.
  bool Inject(const uint8_t* payload,
              size_t length,
              const std::vector<WinDisplayInfo>& displays,
              bool local_yielding = false);

  // Immediately releases any mouse buttons or keyboard keys currently held
  // down by the remote client (e.g. virtual-mouse drag lock or modifier keys)
  // when yielding control to the local user or stopping capture.
  void ReleaseHeldInputs();

  // Compatibility alias for ReleaseHeldInputs().
  void ReleaseHeldButtons();

  static std::optional<std::string> ReadClipboard();
  static bool WriteClipboard(const std::string& text);

 private:
  struct HeldKey {
    uint16_t vk;
    bool extended;
  };

  static constexpr size_t kMaxHeldKeys = 64;

  const WinDisplayInfo* FindDisplay(uint16_t display_id,
                                    const std::vector<WinDisplayInfo>& displays) const;
  bool MoveAbsolutePixel(int32_t px, int32_t py);
  bool SendKeyEvent(uint16_t vk, bool extended, bool down);
  bool SendCombo(uint16_t modifier_vk, uint16_t key_vk, bool extended);
  bool InjectUnicodeText(const char* utf8, size_t len);
  bool InjectShortcut(uint8_t shortcut_id);
  void TrackKeyState(uint16_t vk, bool extended, bool down);

  // Bitmask of remote-held buttons: bit 0 = left, bit 1 = right, bit 2 = middle.
  uint8_t held_buttons_mask_ = 0;
  // Remote-held virtual keys tracked until released or ReleaseHeldInputs().
  std::vector<HeldKey> held_keys_;
};

}  // namespace bao_screen

#endif  // BAO_SCREEN_WINDOWS_WIN_INPUT_H_
