import 'dart:convert';

import 'package:baocode/chat/aside_layers.dart';
import 'package:baocode/chat/chat_screen.dart';
import 'package:baocode/chat/session_links.dart';
import 'package:baocode/chat/side_panel/file_edit.dart';
import 'package:baocode/chat/side_panel/file_open.dart';
import 'package:baocode/chat/side_panel/file_preview.dart';
import 'package:baocode/chat/side_panel/side_panel_view.dart';
import 'package:baocode/ide/ide_explorer.dart';
import 'package:baocode/ide/ide_hover.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/main.dart';
import 'package:baocode/platform/app_edition.dart';
import 'package:baocode/window/app_windows.dart';
import 'package:baocode/workspace/dock_host.dart';
import 'package:baocode/workspace/dock_layout.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../workspace/chat_dock_workspace_test.dart' show kernel;
import 'dock_panels_transfer_test.dart' show inView;
import 'fake_window_host.dart';

void main() {
  testWidgets(
    'files tabs follow and lock independently across restart',
    (tester) async {
      tester.view.physicalSize = const Size(1640, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final store = MemoryPreferenceStore({
        'workbench': {'fixedFilesOwner': 'a'},
      });
      final workspace = Workspace(kernels: [kernel], preferences: store);
      await workspace.load();
      final a = workspace.threads.firstWhere((thread) => thread.id == 'a');
      final b = workspace.threads.firstWhere((thread) => thread.id == 'b');
      final c = workspace.threads.firstWhere((thread) => thread.id == 'c');
      for (final thread in [a, c, b]) {
        workspace.select(thread);
        workspace.pinChatTab(thread);
      }
      final dock = workspace.chatDock.controller;
      dock.open(dockFilesPanelId);
      workspace.chatDock.movePanel(
        dockFilesPanelId,
        target: workspace.chatDock.panelId(b),
        side: DockSide.right,
      );
      await tester.pumpWidget(BaoCodeApp(workspace: workspace));
      await tester.pump();

      DockHost host() => tester.widget(find.byType(DockHost));
      Finder lock(String id) => find.byKey(
        ValueKey(
          id == dockFilesPanelId ? 'file-panel-lock' : 'file-panel-lock:$id',
        ),
      );
      bool locked(String id) =>
          tester.widget<IdeActionButton>(lock(id)).checked;
      Finder filesView(String id) => find.descendant(
        of: find.ancestor(of: lock(id), matching: find.byType(Column)).first,
        matching: find.byType(AgentSidePanelView),
      );
      AgentSidePanelView view(String id) => tester.widget(filesView(id));
      Future<String> newTab(String beside) async {
        host().activate(beside);
        await tester.pump();
        final controller = host().controller;
        final before = controller.openPanelIds.toSet();
        final button = find.descendant(
          of: find.ancestor(of: lock(beside), matching: find.byType(Row)).first,
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is IdeActionButton &&
                widget.tooltip == englishLocalizations.filePanelNewTab,
          ),
        );
        await tester.tap(button);
        await tester.pump();
        return controller.openPanelIds.difference(before).single;
      }

      expect(locked(dockFilesPanelId), isTrue);
      expect(view(dockFilesPanelId).session, same(a.session));
      final first = await newTab(dockFilesPanelId);
      final second = await newTab(first);
      expect(first, startsWith('files:'));
      expect(second, startsWith('files:'));
      expect(
        dock.panelPlacement(second)!.groupId,
        dock.panelPlacement(first)!.groupId,
      );
      host().move(second, target: first, side: DockSide.bottom);
      await tester.pump();
      expect(locked(first), isFalse);
      expect(locked(second), isFalse);
      final firstView = view(first);
      final secondView = view(second);
      expect(firstView.session, same(b.session));
      expect(secondView.session, same(b.session));
      expect(firstView.panel, isNot(same(secondView.panel)));
      final firstTabs = firstView.panel.tabsOf(firstView.tabsKey!);
      final secondTabs = secondView.panel.tabsOf(secondView.tabsKey!);

      const firstFile = '/dock/first.dart';
      const secondFile = '/dock/second.md';
      tester
          .widget<IdeExplorer>(
            find.descendant(
              of: filesView(first),
              matching: find.byType(IdeExplorer),
            ),
          )
          .onOpen(firstFile, true);
      tester
          .widget<IdeExplorer>(
            find.descendant(
              of: filesView(second),
              matching: find.byType(IdeExplorer),
            ),
          )
          .onOpen(secondFile, true);
      await tester.pump();
      expect(firstTabs.files.map((tab) => tab.path), [firstFile]);
      expect(secondTabs.files.map((tab) => tab.path), [secondFile]);
      expect(firstTabs.active?.path, firstFile);
      expect(secondTabs.active?.path, secondFile);
      final edit = SidePanelFileEdit(
        path: secondFile,
        files: secondView.files,
        text: 'second',
      );
      secondView.panel.keepEdit(secondTabs.active!, edit);
      final secondPreview = find.descendant(
        of: filesView(second),
        matching: find.byType(FilePreview),
      );
      tester.widget<FilePreview>(secondPreview).onSourceChanged!(true);
      expect(firstTabs.active!.showSource, isNull);

      await tester.tap(lock(first));
      workspace.select(a);
      await tester.pump();
      expect(view(first).session, same(b.session));
      expect(view(second).session, same(a.session));
      await tester.tap(lock(second));
      workspace.select(c);
      await tester.pump();
      expect(view(first).session, same(b.session));
      expect(view(second).session, same(a.session));
      await tester.tap(lock(second));
      await tester.pump();
      expect(view(second).session, same(c.session));
      expect(locked(first), isTrue);
      expect(locked(second), isFalse);
      workspace.select(b);
      await tester.pump();
      expect(
        view(second).panel.tabsOf(secondView.tabsKey!).active?.path,
        secondFile,
      );
      expect(tester.widget<FilePreview>(secondPreview).showSource, isTrue);
      await tester.tap(lock(second));
      await tester.pump();

      final placement = dock.panelPlacement(second);
      final layout = dock.toJson();
      final saved =
          jsonDecode(jsonEncode(store.preferences)) as Map<String, Object?>;
      expect((saved['workbench'] as Map)['filesBindings'], {
        dockFilesPanelId: 'a',
        first: 'b',
        second: 'b',
      });
      expect(
        (saved['workbench'] as Map).containsKey('fixedFilesOwner'),
        isFalse,
      );

      // Closing an independent tab releases editors from any conversation.
      await tester.tap(lock(second));
      workspace.select(a);
      await tester.pump();
      expect(view(second).session, same(a.session));
      final secondTab = secondTabs.active!;
      host().close(second);
      await tester.pump();
      expect(secondTab.edit, isNull);
      expect(dock.availablePanelIds, isNot(contains(second)));
      expect(dock.openPanelIds, isNot(contains(second)));
      expect(
        (workspace.workbenchView!['filesBindings'] as Map).containsKey(second),
        isFalse,
      );
      host().close(dockFilesPanelId);
      await tester.pump();
      expect(dock.availablePanelIds, contains(dockFilesPanelId));
      await tester.pumpWidget(const SizedBox.shrink());

      final restored = Workspace(
        kernels: [kernel],
        preferences: MemoryPreferenceStore(saved),
      );
      await restored.load();
      await tester.pumpWidget(BaoCodeApp(workspace: restored));
      await tester.pump();
      expect(restored.chatDock.controller.toJson(), layout);
      expect(restored.chatDock.controller.panelPlacement(second), placement);
      expect(
        restored.chatDock.controller.availablePanelIds,
        containsAll([first, second]),
      );
      expect(locked(first), isTrue);
      expect(locked(second), isTrue);
      final restoredB = restored.threads.firstWhere(
        (thread) => thread.id == 'b',
      );
      expect(view(first).session, same(restoredB.session));
      expect(view(second).session, same(restoredB.session));
      final newId = await newTab(second);
      expect(newId, isNot(anyOf(first, second)));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: !AppEdition.isAbyss,
    semanticsEnabled: false,
  );

  testWidgets(
    'floating files tab restores its original split and lock',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final workspace = Workspace(kernels: [kernel]);
      await workspace.load();
      final a = workspace.threads.firstWhere((thread) => thread.id == 'a');
      final b = workspace.threads.firstWhere((thread) => thread.id == 'b');
      workspace.select(a);
      final windows = AppWindows(
        host: FakeWindowHost(tester.view),
        workspace: workspace,
        l10n: () => englishLocalizations,
        nextFrame: () => tester.binding.endOfFrame,
      );
      addTearDown(windows.dispose);
      await windows.start();
      await tester.pumpWidget(
        BaoCodeApp(workspace: workspace, windows: windows),
        wrapWithView: false,
      );
      await tester.pump();

      DockHost host() => tester.widget(inView(0, find.byType(DockHost)));
      const id = 'files:float';
      final dock = host().controller;
      dock.registerPanel(id);
      dock.open(id);
      host().move(
        id,
        target: workspace.chatDock.panelId(a),
        side: DockSide.right,
      );
      dock.resize('', .62);
      await tester.pump();
      final placement = dock.panelPlacement(id);
      final layout = dock.toJson();
      Future<void> frames() async {
        for (var i = 0; i < 7; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      host().onPanelDragEnd!(
        id,
        globalPosition: const Offset(1500, 300),
        insideDock: false,
      );
      await frames();
      final window = windows.windowForTab(id)!;
      expect(dock.isPanelBlocked(id), isTrue);
      expect(window.panel!.tabId, id);
      expect(window.panel!.filesLocked, isFalse);
      final spec = PanelSpec.fromJson(jsonDecode(jsonEncode(window.panel)));
      expect(spec?.tabId, id);
      expect(
        spec?.state['dockReturnSplit'],
        window.panel!.state['dockReturnSplit'],
      );
      final back = windows.dockPanel(window.panel!.id);
      await frames();
      expect(await back, same(windows.chat));
      expect(dock.panelPlacement(id), placement);
      expect(dock.toJson(), layout);
      final lock = find.byKey(const ValueKey('file-panel-lock:files:float'));
      expect(tester.widget<IdeActionButton>(lock).checked, isFalse);
      await tester.tap(lock);
      await tester.pump();
      host().onPanelDragEnd!(
        id,
        globalPosition: const Offset(1500, 300),
        insideDock: false,
      );
      await frames();
      final lockedWindow = windows.windowForTab(id)!;
      expect(lockedWindow.panel!.filesLocked, isTrue);
      workspace.select(b);
      await frames();
      expect(lockedWindow.panel!.ownerId, a.id);
      final redock = windows.dockPanel(lockedWindow.panel!.id);
      await frames();
      expect(await redock, same(windows.chat));
      expect(tester.widget<IdeActionButton>(lock).checked, isTrue);
      expect(dock.panelPlacement(id), placement);
      await tester.pumpWidget(
        const ViewCollection(views: []),
        wrapWithView: false,
      );
    },
    skip: !AppEdition.isAbyss,
    semanticsEnabled: false,
  );

  testWidgets(
    'file links reuse an unlocked files panel and open a new one only when all are locked',
    (tester) async {
      tester.view.physicalSize = const Size(1640, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final workspace = Workspace(
        kernels: [kernel],
        preferences: MemoryPreferenceStore(),
      );
      await workspace.load();
      final a = workspace.threads.firstWhere((thread) => thread.id == 'a');
      workspace.openChatTab(a);
      final dock = workspace.chatDock.controller;
      dock.open(dockFilesPanelId);
      workspace.chatDock.movePanel(
        dockFilesPanelId,
        target: workspace.chatDock.panelId(a),
        side: DockSide.right,
      );
      await tester.pumpWidget(BaoCodeApp(workspace: workspace));
      await tester.pump();

      List<String> openFiles() =>
          dock.openPanelIds.where(isFilesPanelId).toList();
      Finder lock(String id) => find.byKey(
        ValueKey(
          id == dockFilesPanelId ? 'file-panel-lock' : 'file-panel-lock:$id',
        ),
      );
      AgentSidePanelView filesView(String id) => tester.widget(
        find.descendant(
          of: find.ancestor(of: lock(id), matching: find.byType(Column)).first,
          matching: find.byType(AgentSidePanelView),
        ),
      );
      void openLink(String path) {
        final chat = tester.widget<ChatScreen>(find.byType(ChatScreen).first);
        chat.fileLinks!.open(FileOpenRequest(path));
      }

      // Unlocked files panel is reused instead of spawning a new panel.
      expect(openFiles(), [dockFilesPanelId]);
      openLink('/dock/first.dart');
      await tester.pump();
      expect(openFiles(), [dockFilesPanelId]);
      expect(
        filesView(dockFilesPanelId).panel
            .tabsOf(filesView(dockFilesPanelId).tabsKey!)
            .active
            ?.path,
        '/dock/first.dart',
      );

      // Lock the only open files panel: clicking a link now opens a new panel.
      await tester.tap(lock(dockFilesPanelId));
      await tester.pump();
      openLink('/dock/second.dart');
      await tester.pump();
      final afterLock = openFiles();
      expect(afterLock.length, 2);
      final secondId = afterLock.firstWhere((id) => id != dockFilesPanelId);
      expect(
        filesView(secondId).panel
            .tabsOf(filesView(secondId).tabsKey!)
            .active
            ?.path,
        '/dock/second.dart',
      );

      // The newly opened files panel is unlocked, so another link reuses it.
      openLink('/dock/third.dart');
      await tester.pump();
      expect(openFiles(), afterLock);
      expect(
        filesView(secondId).panel
            .tabsOf(filesView(secondId).tabsKey!)
            .active
            ?.path,
        '/dock/third.dart',
      );
    },
    skip: !AppEdition.isAbyss,
    semanticsEnabled: false,
  );

  testWidgets(
    'linked collaborative session opens in place from chat and does not blank parent when opened as a tab from sidebar',
    (tester) async {
      tester.view.physicalSize = const Size(1640, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final workspace = Workspace(
        kernels: [kernel],
        preferences: MemoryPreferenceStore(),
      );
      await workspace.load();
      final parent = workspace.threads.firstWhere((thread) => thread.id == 'a');
      final child = workspace.threads.firstWhere((thread) => thread.id == 'b');
      workspace.attachChild(child, parent);
      workspace.openChatTab(parent);

      await tester.pumpWidget(BaoCodeApp(workspace: workspace));
      await tester.pump();

      // 1. Clicking collaborative session from inside main session opens in place.
      final countBefore = workspace.openChats.length;
      final chatElement = tester.element(find.byType(ChatScreen).first);
      SessionLinks.of(chatElement)!.open(child.id!);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(workspace.openChats.length, countBefore);
      expect(workspace.openChats, contains(child));
      expect(workspace.openChats, isNot(contains(parent)));
      expect(find.byType(AsideLayers), findsOneWidget);

      // Back to parent restores parent in place.
      final childScreen = tester.widget<ChatScreen>(
        find.byWidgetPredicate(
          (w) => w is ChatScreen && identical(w.session, child.session),
        ),
      );
      childScreen.back!.onBack();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(workspace.openChats.length, countBefore);
      expect(workspace.openChats, contains(parent));
      expect(workspace.openChats, isNot(contains(child)));

      // 2. Opening collaborative session from sidebar opens a new tab alongside
      // parent without blanking the parent tab when switching back.
      workspace.select(child);
      await tester.pump();
      expect(workspace.openChats, containsAll([parent, child]));

      // Switch back to parent tab and confirm parent's ChatScreen is mounted
      // and visible with no duplicate GlobalKey error.
      workspace.select(parent);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(
        find.byWidgetPredicate(
          (w) => w is ChatScreen && identical(w.session, parent.session),
        ),
        findsOneWidget,
      );
    },
    skip: !AppEdition.isAbyss,
    semanticsEnabled: false,
  );
}
