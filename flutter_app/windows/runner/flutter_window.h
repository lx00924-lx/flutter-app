#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Windows 全局多媒体键 → Dart（音乐播放控制，2026-12-16 晚新增）。
  //
  // 注册的四个键：VK_MEDIA_PLAY_PAUSE / NEXT_TRACK / PREV_TRACK / STOP。
  // 同时处理前台窗口收到的 WM_APPCOMMAND，两条路都转发给 Dart 同一个命令。
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      music_hotkey_channel_;
  // 系统 Known Folder 查询（2026-12-16 晚）：getMusicDirectory。
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      platform_paths_channel_;
  bool music_hotkeys_registered_[4] = {false, false, false, false};
  ULONGLONG music_hotkey_last_[4] = {0, 0, 0, 0};

  void RegisterMusicHotkeys();
  void UnregisterMusicHotkeys();
  void SendMusicHotkeyCommand(int index);
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
