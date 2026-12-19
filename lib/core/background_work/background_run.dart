import 'dart:async';

import 'package:flutter/material.dart';
import 'package:night_reader/core/background_work/work_phase.dart';
import 'package:night_reader/core/diagnostics/app_log_service.dart';
import 'package:night_reader/core/background_work/background_work.dart';
import 'package:night_reader/shared/navigation/root_navigator.dart';

/// 頁面那層自己記的：工作不知道的那幾段。做著時頁面與通知讀工作本身的階段
/// （[BackgroundRun.workPhase]）。
enum _RunStage {
  /// 頁面剛推入，推入動畫還沒播完；由入口開的新工作已經佔著位置
  /// （[BackgroundRuns.adopt]），還沒有通知。
  notStarted,

  /// 工作在跑（含正在暫停、正在結束）。
  working,

  /// 工作停在做完的那一步回來了，等使用者。
  paused,

  /// 暫停中按了繼續、正在讀回存檔。
  resuming,

  /// 暫停中按了結束、正在收尾（刪存檔、寫結果）。
  endingPaused,

  /// 做完（含結束、出錯）。
  finished,
}

/// 一件背景工作的頁面那一半：頁面關了照跑，入口再按推回同一件（ADR 0058）。
/// 做完、而且有頁面開著看過結果之後，最後一頁關掉才算結束。開 App 時讀回的
/// 可以是暫停中（[paused]）或做完還沒看過（[finished]，放到背景的搜尋）。
///
/// 能暫停的（[canPause]）：按暫停、從最近使用滑掉或被系統收掉都停在做完的
/// 那一步，位置空出來；按繼續（[resume]）從那裡接著做，按結束（[end]）收尾、
/// 結果留著。暫停中的還沒結束：入口推回它，不開新的一件。
abstract class BackgroundRun extends ChangeNotifier implements BackgroundJob {
  BackgroundRun({
    BackgroundWork? work,
    NavigatorState? Function()? navigator,
    bool paused = false,
    bool finished = false,
  }) : _work = work ?? BackgroundWork.instance,
       _navigator = navigator ?? (() => rootNavigatorKey.currentState),
       _stage = finished
           ? _RunStage.finished
           : paused
           ? _RunStage.paused
           : _RunStage.notStarted {
    // 暫停中的頁面要知道位置空出來了沒，「繼續」才跟著能按。
    _work.addListener(_slotChanged);
  }

  void _slotChanged() {
    if (isPaused) notifyListeners();
  }

  @override
  void dispose() {
    // 佔著位置卻沒開始就不做了：位置還回去。
    if (_stage == _RunStage.notStarted) _work.end(this);
    _work.removeListener(_slotChanged);
    super.dispose();
  }

  final BackgroundWork _work;
  final NavigatorState? Function() _navigator;

  _RunStage _stage;

  /// 做完之後有頁面開著看過結果（和做完同時成立，不是階段）。
  bool _seen = false;
  int _pages = 0;
  Route<void>? _topRoute;

  /// 頁面與通知讀的階段（階段表見 `docs/state-machines.md`「背景工作的生命
  /// 週期」）：做著時照工作本身，其他時候照頁面那層記的。工作本身已經停好、
  /// 頁面那層還在收尾（存檔、刪存檔、寫過去的找書）時，照它要去的那一頭：
  /// 停好的是正在暫停，做完的是正在結束。
  WorkPhase get phase => switch (_stage) {
    _RunStage.notStarted => WorkPhase.ready,
    _RunStage.working => switch (workPhase) {
      WorkPhase.pausing || WorkPhase.paused => WorkPhase.pausing,
      WorkPhase.ending || WorkPhase.finished => WorkPhase.ending,
      _ => WorkPhase.running,
    },
    _RunStage.paused => WorkPhase.paused,
    _RunStage.resuming => WorkPhase.resuming,
    _RunStage.endingPaused => WorkPhase.ending,
    _RunStage.finished => WorkPhase.finished,
  };

  /// 工作本身走到哪：做著、正在暫停、正在結束。
  @protected
  WorkPhase get workPhase;

  bool get isFinished => _stage == _RunStage.finished;

  /// 暫停中：停在做完的那一步，等使用者按繼續或結束（按了繼續正在讀回、按了
  /// 結束正在收尾的也算，頁面照舊畫暫停中的樣子）。
  bool get isPaused => switch (_stage) {
    _RunStage.paused || _RunStage.resuming || _RunStage.endingPaused => true,
    _ => false,
  };

  /// 正在跑（含按了暫停或結束、還沒停好）。
  bool get isRunning => _stage == _RunStage.working;

  /// 暫停中按了繼續、正在讀回存檔，或按了結束、正在收尾。
  bool get isSettling =>
      _stage == _RunStage.resuming || _stage == _RunStage.endingPaused;

  /// 開著這一件的頁面數。
  @protected
  int get openPages => _pages;

  /// 做完而且看過了：入口可以收掉它、下次重開一件。
  bool get isDone => isFinished && _seen && _pages == 0;

  /// 頁面的「繼續」能不能按：暫停中，而且沒有別的背景工作在跑。
  bool get canResume => _stage == _RunStage.paused && !_work.isBusy;

  /// 這件工作暫停後能接著做。不能的，暫停照結束處理。
  bool get canPause => false;

  /// 做著時通知欄的樣子；正在暫停或結束時換成「正在暫停…」「正在結束…」
  /// （[status]）。
  @protected
  BackgroundWorkStatus get runningStatus;

  /// 通知欄這時要顯示的樣子。
  BackgroundWorkStatus get status {
    final running = runningStatus;
    final phase = this.phase;
    if (!phase.settling) return running;
    return BackgroundWorkStatus.settling(
      running.title,
      pausing: phase == WorkPhase.pausing,
      progress: running.progress,
    );
  }

  /// 開始做或接著做；暫停好了回傳 [WorkPhase.paused]，做完（結束、出錯也算）
  /// 回傳 [WorkPhase.finished]。
  @protected
  Future<WorkPhase> run();

  /// 結束：正在做的那一件不改書源，已經存的照存。
  void stop();

  /// 暫停：停在做完的那一步。能暫停的才會叫。
  void pause() {}

  /// 暫停中按了結束：收尾、結果留著（找書存成過去的找書）。
  Future<void> endPaused() async {}

  /// 按了繼續：讀回存檔、建好接著做要換上的新工作（還不換上）；接不下去
  /// 傳回 false。
  Future<bool> prepareResume() async => false;

  /// 換上 [prepareResume] 建好的新工作：位置空著、等的時候沒按結束才叫。
  void commitResume() {}

  /// [prepareResume] 建好的不用了（等的時候按了結束、位置被別件佔了）：放掉。
  void discardResume() {}

  /// 這一件的頁面。
  Widget page();

  /// 推這一件的頁面都用這個路由：推入動畫播完前（連第一幀都還沒畫、頁面還沒
  /// 建立）就返回的，返回動畫播完後在背景開始。頁面建立過的由 [detach] 接手。
  Route<void> pageRoute() {
    final route = MaterialPageRoute<void>(builder: (_) => page());
    unawaited(route.completed.then((_) => _startIfLeft()));
    return route;
  }

  /// 佔著位置、沒有頁面開著卻還沒開始：使用者按了開始，照樣在背景跑（同開始後
  /// 返回）。
  void _startIfLeft() {
    if (_pages == 0 &&
        _stage == _RunStage.notStarted &&
        identical(_work.current, this)) {
      start();
    }
  }

  /// 做完之後在結果頁刪了、併了幾次書源：書源管理看到它變了就重讀清單。
  int get sourceEdits => 0;

  /// 工作做完之後放掉資源。
  void disposeWork();

  /// 入口按下去就佔住位置（[BackgroundRuns.adopt]），推入動畫播完才開始。
  bool _reserve() => _work.reserve(this);

  /// 推入動畫播完才開始（ADR 0018）：頁面呼叫；動畫播完前就返回的，頁面拆掉後
  /// 開始（[detach]）。要在 App 看得到時開始，Android 才肯開前景服務。
  void start() {
    if (_stage != _RunStage.notStarted) return;
    _launch();
  }

  void _launch() {
    // 先換成做著：通知照做著的樣子送。
    final before = _stage;
    _stage = _RunStage.working;
    if (!_work.begin(this, status)) {
      // 入口佔過位置、繼續也看過位置空著，走到這裡是漏掉了一條路。
      _stage = before;
      AppLog.e('BackgroundRun: 背景工作的位置被別件佔著，沒開始');
      return;
    }
    WorkPhase ended = WorkPhase.finished;
    unawaited(
      run().then((value) => ended = value).whenComplete(() {
        if (ended == WorkPhase.paused) {
          _stage = _RunStage.paused;
        } else {
          _finish();
        }
        _work.end(this);
        notifyListeners();
      }),
    );
  }

  void _finish() {
    _stage = _RunStage.finished;
    if (_pages > 0) _seen = true;
  }

  /// 頁面的「繼續」：位置空著才接著做。
  Future<void> resume() async {
    if (!canResume) return;
    _stage = _RunStage.resuming;
    notifyListeners();
    try {
      if (!await prepareResume()) return;
      // 讀回的時候按了結束、或位置被別件佔了：建好的不用了。
      if (_stage != _RunStage.resuming || _work.isBusy) {
        discardResume();
        return;
      }
      commitResume();
      _launch();
    } finally {
      if (_stage == _RunStage.resuming) _stage = _RunStage.paused;
      notifyListeners();
    }
  }

  /// 頁面的「暫停」：不能暫停的工作照結束處理。
  void pauseNow() {
    if (phase != WorkPhase.running) return;
    canPause ? pause() : stop();
    changed();
  }

  /// 頁面與通知的「結束」：做著的停下收尾（正在暫停的也是：結束蓋過暫停），
  /// 暫停中的直接收尾。
  Future<void> end() async {
    switch (_stage) {
      case _RunStage.working:
        stop();
        changed();
        return;
      case _RunStage.paused || _RunStage.resuming:
        _stage = _RunStage.endingPaused;
        notifyListeners();
        try {
          await endPaused();
        } finally {
          _finish();
          notifyListeners();
        }
      case _RunStage.notStarted || _RunStage.endingPaused || _RunStage.finished:
        return;
    }
  }

  /// 工作的內容變了：更新通知。
  @protected
  void changed() {
    // 工作本身停好或做完之後不再送：通知留在「正在暫停…」「正在結束…」，
    // 等收尾完一次收掉，不會又放回按鈕。
    if (isRunning && workPhase.active) _work.update(this, status);
  }

  /// 頁面打開與關掉時呼叫，算有沒有人看著。
  void attach() {
    _pages++;
    if (isFinished) _seen = true;
  }

  /// 最上面那一頁的路由：點通知時它已經在最上面就不再推一頁。
  set route(Route<void>? route) => _topRoute = route;

  void detach() {
    _pages--;
    if (_pages > 0) return;
    _topRoute = null;
    // 推入動畫播完前就返回：頁面還在拆，拆完再開始；開始前又打開了頁面的，由
    // 那一頁開始。
    if (_stage == _RunStage.notStarted) {
      scheduleMicrotask(_startIfLeft);
      return;
    }
    // 頁面還在拆：等它的監聽都拿掉，再讓書源管理收掉這一件。
    if (isDone) scheduleMicrotask(notifyListeners);
  }

  @override
  void pauseFromSystem() => pauseNow();

  @override
  void endFromSystem() => unawaited(end());

  @override
  void openFromNotification() {
    final navigator = _navigator();
    if (navigator == null) return;
    final top = _topRoute;
    if (top != null && top.isCurrent) return;
    unawaited(navigator.push(pageRoute()));
  }
}

class BackgroundRuns extends ChangeNotifier {
  BackgroundRuns({this.newEndsPaused = false});

  final bool newEndsPaused;

  BackgroundRun? _current;

  BackgroundRun? get current => _current;

  /// 舊結果已經看過、頁面也關了（或暫停中、而且開新的會結束它），才可以開始
  /// 下一件。
  bool get canStartNew {
    final run = _current;
    return run == null ||
        run.isDone ||
        (newEndsPaused && run.isPaused && !run.isSettling);
  }

  /// 修完但還沒看過結果時，不允許新工作覆蓋舊結果。
  /// 回傳 false 時由呼叫端收掉尚未開始的新工作。
  ///
  /// 入口開的新工作在這裡佔住背景工作的位置（推入動畫播完才開始）：位置被別件
  /// 佔了也回傳 false，暫停中的那件照舊。讀回的暫停中、做完的不佔。
  bool adopt(BackgroundRun run) {
    if (!canStartNew) return false;
    if (run._stage == _RunStage.notStarted && !run._reserve()) return false;
    final previous = _current;
    if (previous != null && previous.isPaused) {
      _current = null;
      previous.removeListener(_changed);
      // 收尾完才放掉：結束要刪存檔、寫結果，途中還會通知。
      unawaited(
        previous.end().whenComplete(() {
          previous
            ..disposeWork()
            ..dispose();
        }),
      );
    }
    _drop();
    _current = run..addListener(_changed);
    notifyListeners();
    return true;
  }

  void _changed() {
    final run = _current;
    if (run != null && run.isDone) _drop();
    notifyListeners();
  }

  void _drop() {
    final run = _current;
    if (run == null || !run.isDone) return;
    _current = null;
    run.removeListener(_changed);
    // 常是在這一件自己的通知裡走到這裡（看過結果、頁面關掉）：等它通知完
    // 再放掉，不然是在通知中途拆掉它的監聽清單。
    scheduleMicrotask(() {
      run
        ..disposeWork()
        ..dispose();
    });
  }
}

bool backgroundWorkIdle() => !BackgroundWork.instance.isBusy;
