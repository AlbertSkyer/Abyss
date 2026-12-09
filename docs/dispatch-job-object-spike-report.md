# Dispatch C：独立 Windows Job Object 专项验证

日期：2026-12-09；分支 `feat/dispatch-job-object-spike`；Windows 11 x64。

## 结论与放行边界

**独立原生 PE 进程树模块及本任务指定的三项真机专项验证通过。**
这不是完整门槛 C 或真实 Dispatch 后端的放行证明：尚未接入任何生产
Worker，不能据此启用真实自动派发/接棒。

本次文件：
- `lib/dispatch/windows_job_process.dart`：独立 FFI/Win32 启动、纳管、查询与退出证明。
- `test/dispatch/windows_job_process_test.dart`：六个定向用例。
- `test/dispatch/fixtures/windows_job_fixture.dart`：仅测试使用的原生目标源码。
- `pubspec.yaml` / `pubspec.lock`：将已锁定的 `ffi 2.2.0`、`win32 6.4.0` 声明为直接依赖；版本未升级。

## 实现

- 非 Windows 调用 `start()` 明确抛 `UnsupportedError`。
- 仅接受绝对原生 `.exe` 路径，不经 shell，不进行 PATH 搜索；NUL 参数拒绝。
- 使用未命名、不可继承的 `CreateJobObjectW`，零初始化
  `JOBOBJECT_EXTENDED_LIMIT_INFORMATION`，限制位只有
  `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE (0x2000)`；无两种 breakaway 许可。
  设置后读回限制并严格比较。
- `CreateProcessW(CREATE_SUSPENDED | CREATE_NO_WINDOW, bInheritHandles=false)`；
  在 `ResumeThread` 前 `AssignProcessToJobObject` 和 `IsProcessInJob`
  确认，读取 `GetProcessTimes`。失败终止本次创建的挂起根、清理句柄；
  不回退普通启动或 taskkill。记录根 PID 和原始 FILETIME 创建时间。
- `queryActiveProcessCount()` 查询 `JobObjectBasicAccountingInformation`；
  `waitForTreeExit()` 同时要求根句柄已 signaled 和 Job `ActiveProcesses == 0`。
  以异步延迟轮询，不在 Dart isolate 中作阻塞原生等待。超时不释放句柄，
  不制造退出证据。`terminateTree()` 先 `TerminateJobObject` 再等待双条件。
- `dispose()` 对活树先终止并确认归零，再关线程、进程、Job 句柄；幂等。
  未确认退出时保留句柄以便重试。

## 测试夹具与真实运行证据

测试 setUpAll 从已解析 Flutter SDK 定位 Dart，将夹具编译到新建临时目录的
`job fixture.exe`；运行该原生 PE。根通过 `CreateProcessW` 直接启动同一 PE
为子进程（相对测试宿主是孙进程），孙存活 1500 ms / 30000 ms。PID 和状态
仅写测试新建临时目录，清理只作用于本测试拥有的 Job 与文件。

```text
flutter analyze lib/dispatch/windows_job_process.dart test/dispatch/windows_job_process_test.dart test/dispatch/fixtures/windows_job_fixture.dart
Analyzing 3 items...
No issues found! (ran in 3.2s)

flutter test --reporter expanded test/dispatch/windows_job_process_test.dart
00:00 +0: (setUpAll)
00:03 +0: root exit with a grandchild still live: count stays > 0 until tree exit
root 49192 exited; ActiveProcesses=2; grandchild 42884 alive=true
waitForTreeExit returned after 1448 ms; ActiveProcesses=0; grandchild alive=false; root creationTime=134412718145631781
00:04 +1: terminateTree cancels the whole tree, leaving no orphan grandchild
terminateTree returned after 21 ms; ActiveProcesses=0; root alive=false; grandchild 33080 alive=false
00:04 +2: a child requesting breakaway is refused by the job
CREATE_BREAKAWAY_FROM_JOB result: created=false error=5
00:04 +3: dispose stops a live tree and is idempotent
00:05 +4: native argv preserves empty, Unicode, quotes and trailing slashes
00:05 +5: rejects non-native or relative executables without launching
00:05 +6: All tests passed!
```

额外覆盖：根退孙留时 50 ms 等待超时后活动计数仍大于零；活树 dispose 与
重复 dispose；空参数、Unicode、引号、尾部反斜杠的 argv 传递。
测试用 `OpenProcess(PROCESS_SYNCHRONIZE)` 和零超时
`WaitForSingleObject` 独立检查本次 PID 的退出，不只信计数。

## 实际遇到的问题（不可省略）

1. 新 worktree 第一次测试在 native asset hook 因缺 `rustup` 失败，尚未运行测试。
   按任务指示复制主检出的 `packages/bao_iroh/build/prebuilt/x86_64-pc-windows-msvc/`
   到同名 gitignored 目录，随后 hook 通过。未安装 SDK，未复制凭据。
2. Flutter 测试宿主不支持 `Isolate.packageConfig`；改读该 worktree 的
   `.dart_tool/package_config.json` 定位 SDK。
3. **直接 `dart.exe <script>` 不是已验收的受管档案。** 初版脚本夹具测试中，
   自然退出通过，但取消后 Job 计数已为零而脚本孙 PID 仍存活，且孙侧
   `CREATE_BREAKAWAY_FROM_JOB` 返回成功。这条启动链未完成根因定位，不能将
   其当作通过证据。将同一逻辑预编译为原生 PE 并直接执行后，取消和 breakaway
   均通过。最终交付只验收直接原生 PE 夹具；不能推导所有原生 launcher、
   Dart CLI、实际 Worker 后端都已具备相同边界。失败探针使用的长活进程
   自然存活上限 30 秒；意外成功的 breakaway 目标始终挂起并由其创建者终止。

## 未验证/未完成的生产门槛

- 未接生产 CLI，未证明 App 内 SDK MCP、用户 MCP、hooks、外部服务或其他
  启动入口均被关闭/纳入；继承环境和工作目录需要生产适配器另作准入。
- 未做纳管失败哨兵故障注入、宿主崩溃 kill-on-close、重启后未知/持锁对账。
- 未做产品 GUI、双实例、Release/安装包或其他架构验收；不声称产品通过。
- 未跑全量测试，未操作任何现存 Abyss/BaoCode 进程，未提交或 push。
