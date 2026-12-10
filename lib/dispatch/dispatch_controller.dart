import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../kernel/claude_code/claude_haiku.dart' show withUsageSession;
import '../kernel/claude_code/local_claude_io.dart';
import '../models/model_provider.dart';
import '../models/model_providers.dart';
import '../models/model_runtime.dart' show providerLaunchEnvironment;
import '../platform/data_dir.dart';
import '../usage/usage_ledger.dart';
import 'claude_worker_adapter.dart';
import 'commit_push_executor.dart';
import 'dispatch_demo_panel.dart';
import 'dispatch_git_adapter.dart';
import 'dispatch_models.dart';
import 'dispatch_scheduler.dart';
import 'dispatch_store.dart';
import 'repo_identity.dart';
import 'sqlite_dispatch_store.dart';

/// The app owns one controller regardless of how many views display the queue.
class DispatchController extends ChangeNotifier {
  DispatchController({
    required DispatchStore store,
    required RepoIdentityResolver identity,
    required DispatchWorkerAdapter worker,
    DispatchCommitAdapter? commit,
    this.commitExecutor,
  }) {
    initialized = _initialize(() async {
      await _start(store, identity, worker, commit);
    });
  }

  DispatchController.production({String? databasePath}) {
    initialized = _initialize(() => _openProduction(databasePath));
  }

  static final shared = DispatchController.production();

  late final Future<void> initialized;
  final demo = DispatchDemoController();
  CommitPushExecutor? commitExecutor;
  DispatchScheduler? _scheduler;
  RandomAccessFile? _owner;
  SqliteDispatchStore? _database;
  bool _ready = false;
  bool _disposed = false;
  Object? _error;
  List<DispatchTask> _tasks = const [];

  List<DispatchTask> get tasks => _tasks;
  Object? get error => _scheduler?.dispatchError ?? _error;
  bool get isReady => _ready && error == null && !_disposed;

  Future<void> _initialize(Future<void> Function() open) async {
    try {
      await open();
    } catch (error, stack) {
      _record(error, stack);
      await _closeProduction();
    }
    if (!_disposed) notifyListeners();
  }

  Future<void> _openProduction(String? databasePath) async {
    if (kIsWeb || !Platform.isWindows) {
      throw UnsupportedError('真实任务队列目前仅支持 Windows');
    }
    final path =
        databasePath ??
        p.join(DataDirectory.current.path, 'dispatch', 'queue.db');
    await Directory(p.dirname(path)).create(recursive: true);
    // Serialize recovery, not just SQLite writes. A second live process must
    // never mark the first one's in-flight attempts as interrupted.
    final owner = await File('$path.owner').open(mode: FileMode.append);
    try {
      await owner.lock(FileLock.exclusive);
    } on FileSystemException {
      await owner.close();
      throw StateError('无法取得队列独占锁；另一个 Abyss 进程可能正在调度');
    }
    _owner = owner;
    final store = _database = await SqliteDispatchStore.open(path);
    final git = _findGit();
    final executor = commitExecutor = CommitPushExecutor(
      gitExecutable: git,
      managedWindows: true,
    );
    await _start(
      store,
      WindowsGitRepoIdentityResolver(gitExecutablePath: git),
      const _LocalClaudeWorker(),
      ProcessDispatchGitAdapter(executor),
      previousOwnerConfirmedExited: true,
    );
  }

  Future<void> _start(
    DispatchStore store,
    RepoIdentityResolver identity,
    DispatchWorkerAdapter worker,
    DispatchCommitAdapter? commit, {
    bool previousOwnerConfirmedExited = false,
  }) async {
    if (_disposed) return;
    final scheduler = _scheduler = DispatchScheduler(
      store: store,
      identity: identity,
      worker: worker,
      commit: commit,
      onChanged: _refresh,
    );
    await scheduler.start(
      previousOwnerConfirmedExited: previousOwnerConfirmedExited,
    );
    _ready = true;
    await _refresh();
  }

  Future<void> _refresh() async {
    if (_disposed) return;
    try {
      _tasks = List.unmodifiable(await _scheduler!.tasks());
    } catch (error, stack) {
      _record(error, stack);
    }
    if (!_disposed) notifyListeners();
  }

  void _record(Object error, StackTrace stack) {
    _error ??= error;
    debugPrint('Dispatch 调度已停用: $error\n$stack');
  }

  Future<DispatchTask> enqueue({
    required String requestId,
    required String title,
    required String prompt,
    required String projectPath,
    List<DispatchStage> stages = DispatchStage.lightweight,
    required DispatchTaskSpec spec,
  }) async {
    await initialized;
    if (demo.isDemo) throw StateError('请退出演示后再加入真实队列');
    if (!isReady) throw StateError('调度不可用：${error ?? '未初始化'}');
    final task = await _scheduler!.enqueue(
      requestId: requestId,
      title: title,
      prompt: prompt,
      projectPath: p.normalize(projectPath),
      stages: stages,
      spec: spec,
    );
    await _refresh();
    return task;
  }

  Future<void> apply(Future<void> Function(DispatchScheduler) operation) async {
    await initialized;
    if (demo.isDemo || !isReady) throw StateError('真实调度当前不可用');
    await operation(_scheduler!);
    await _refresh();
  }

  @visibleForTesting
  Future<void> settle() async {
    await initialized;
    await _scheduler?.settle();
    if (_scheduler != null) await _refresh();
  }

  Future<void> _closeProduction() async {
    try {
      await _database?.close();
    } finally {
      await _owner?.close();
      _database = null;
      _owner = null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    demo.dispose();
    // The production instance lives for the app lifetime. On disposal, stop
    // claiming; if a handoff is already running, do not release its owner lock.
    _scheduler?.stop();
    if (!_ready) unawaited(initialized.then((_) => _closeProduction()));
    super.dispose();
  }

  static String _findGit() {
    final env = Platform.environment;
    final candidates = [
      for (final name in ['ProgramFiles', 'ProgramW6432', 'ProgramFiles(x86)'])
        if (env[name] case final root?) p.join(root, 'Git', 'cmd'),
      ...?env['PATH']
          ?.split(';')
          .map((value) => value.trim().replaceAll('"', '')),
    ];
    for (final dir in candidates) {
      if (!RegExp(r'^[A-Za-z]:[\\/]').hasMatch(dir)) continue;
      final path = p.join(dir, 'git.exe');
      if (File(path).existsSync()) return path;
    }
    throw StateError('找不到原生 git.exe，请安装 Git for Windows 或将其加入 PATH');
  }
}

/// Resolve the worker's upstream without inheriting the app's CLI profile.
@visibleForTesting
Future<Map<String, String>> resolveDispatchProviderEnvironment({
  required String taskId,
  required ModelProviders providers,
  required bool recordUsage,
  required Map<String, String> systemEnvironment,
  Future<Map<String, String>> Function(ModelProvider, String) launch =
      providerLaunchEnvironment,
}) async {
  bool usable(ModelProvider provider, ProviderModel model) =>
      provider.enabled &&
      provider.protocol != ProviderProtocol.agy &&
      provider.protocolOf(model) != ProviderProtocol.agy &&
      provider.protocolOf(model).supportedInEdition &&
      model.enabled &&
      !model.missing &&
      !model.kind.generatesImages;

  Future<Map<String, String>> configured(
    ModelProvider provider,
    ProviderModel model,
  ) async {
    final env = await launch(provider, model.id);
    return ClaudeWorkerAdapter.filterProviderEnvironment(
      recordUsage ? withUsageSession(env, 'dispatch:$taskId') : env,
    );
  }

  final preferred = providers.resolve(providers.defaultModel);
  if (preferred case (final provider, final model)
      when usable(provider, model) &&
          (provider.connected || provider.endpointOf(model) != null)) {
    return configured(provider, model);
  }
  for (final provider in providers.enabled) {
    if (!provider.connected) continue;
    for (final model in provider.enabledModels) {
      if (usable(provider, model)) return configured(provider, model);
    }
  }
  return ClaudeWorkerAdapter.filterProviderEnvironment({
    for (final MapEntry(:key, :value) in systemEnvironment.entries)
      if (key.startsWith('ANTHROPIC_') ||
          key == 'NO_PROXY' ||
          key == 'no_proxy')
        key: value,
  });
}

/// Resolve at attempt time so editing the CLI or upstream settings does not
/// require reopening the queue.
class _LocalClaudeWorker implements DispatchWorkerAdapter {
  const _LocalClaudeWorker();

  @override
  Future<void> start(DispatchTask task, DispatchReport report) async {
    final ClaudeWorkerAdapter adapter;
    var setupError = '未能定位原生 Claude Code .exe；请检查设置后重试。';
    try {
      final cli = await LocalClaude.locate(install: false);
      final exe = cli.executable;
      if (!p.windows.isAbsolute(exe) ||
          !exe.toLowerCase().endsWith('.exe') ||
          !await File(exe).exists()) {
        throw StateError('请在设置中选择原生 Claude Code .exe；不支持脚本或普通进程回退');
      }
      setupError = '未能准备 Dispatch Worker 的模型上游；请检查模型或代理设置后重试。';
      adapter = ClaudeWorkerAdapter(
        executable: exe,
        providerEnvironment: await resolveDispatchProviderEnvironment(
          taskId: task.taskId,
          providers: ModelProviders.current,
          recordUsage: UsageLedger.current.enabled,
          systemEnvironment: Platform.environment,
        ),
      );
    } catch (_) {
      // No managed process was attempted: known failure with proof of no start.
      final attempt = task.activeAttemptId;
      if (await report((
        attemptId: attempt,
        kind: DispatchEventKind.result,
        detail: null,
        result: (
          outcome: DispatchOutcome.failure,
          error: setupError,
          commitHash: null,
        ),
      ))) {
        await report((
          attemptId: attempt,
          kind: DispatchEventKind.exited,
          detail: null,
          result: null,
        ));
      }
      return;
    }
    await adapter.start(task, report);
  }
}
