import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ───────────────────────── Colours ─────────────────────────
// Night-blue palette, matching the Today and Night artwork.
// Keep kCream for readable text on dark surfaces; kCanvas is the page background.
const kCream = Color(0xFFF1F6FA);
const kCanvas = Color(0xFF102C4C);
const kCanvasDeep = Color(0xFF071A31);
const kBrown = Color(0xFF173858); // deep blue: primary cards and navigation
const kClay = Color(0xFF35689C); // mid blue: primary actions and completed cards
const kGreen = Color(0xFF1C4774); // royal blue: progress and calendar
const kBorder = Color(0xFF9AD0E2);
const kMutedInk = Color(0xFFB7CCDD);

// Lighter tints for chart lines, heatmap cells and layered card details.
final kSage = Color.lerp(kGreen, kCream, 0.55)!;
const kPeach = Color(0xFFB5D8EA);
const kSky = Color(0xFF5FA8E0); // chart marks, bright enough on deep blue
const kOrange = Color(0xFFFFB45C); // streak and overdue only

const kDayNames = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const kMonthNames = [
  'January', 'February', 'March', 'April', 'May', 'June', 'July',
  'August', 'September', 'October', 'November', 'December'
];

Color cream(double alpha) => kCream.withValues(alpha: alpha);

// Headings use League Gothic (written in capitals). Everything else is light Barlow.
const kHeadingFont = 'LeagueGothic';
const kBodyFont = 'Barlow';

TextStyle heading(double size, [Color color = kCream]) => TextStyle(
    fontFamily: kHeadingFont,
    fontSize: size * 1.18,
    fontWeight: FontWeight.w400,
    height: 1.0,
    letterSpacing: 0,
    color: color);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  // Tasks load while the opening screen is showing.
  runApp(MyApp(store: TaskStore()));
}

// ───────────────────────── Data ─────────────────────────

/// '2026-12-29' style key, one per calendar day.
String dayKey(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// The date [n] days before today.
DateTime daysAgo(int n) {
  final now = DateTime.now();
  return DateTime(now.year, now.month, now.day - n);
}

double meanOf(Iterable<double?> values) {
  final list = values.whereType<double>().toList();
  if (list.isEmpty) return 0;
  return list.reduce((a, b) => a + b) / list.length;
}

class Task {
  Task({
    required this.id,
    required this.title,
    required this.day,
    this.minutes,
    this.done = false,
    this.doneDay,
    this.doneAt,
    int? createdAt,
  }) : createdAt = createdAt ?? DateTime.now().millisecondsSinceEpoch;

  final String id;
  String title;

  /// The day the task is due.
  String day;

  /// Due time as minutes after midnight. Null means "any time that day".
  int? minutes;

  bool done;

  /// The day it was ticked off. This is what marks the calendar.
  String? doneDay;

  /// The exact moment it was ticked off, in milliseconds.
  int? doneAt;

  /// Timestamp when this task was created; used to animate deadline progress.
  final int createdAt;

  /// With no time, the task lasts for the rest of its day (not 24 hours).
  DateTime get due {
    final d = DateTime.parse(day);
    final m = minutes;
    return m == null
        ? DateTime(d.year, d.month, d.day, 23, 59, 59)
        : DateTime(d.year, d.month, d.day, m ~/ 60, m % 60, 59);
  }

  bool get overdue => !done && DateTime.now().isAfter(due);

  bool get onTime {
    if (!done) return false;
    final at = doneAt;
    if (at != null) {
      return !DateTime.fromMillisecondsSinceEpoch(at).isAfter(due);
    }
    return doneDay == null || doneDay!.compareTo(day) <= 0;
  }

  /// Finished after the deadline, or still open past it.
  bool get isLate => done ? !onTime : overdue;

  /// How far past the deadline. Null if the finish time was never saved.
  Duration? get lateness {
    if (!isLate) return Duration.zero;
    if (!done) return DateTime.now().difference(due);
    final at = doneAt;
    if (at == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(at).difference(due);
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'day': day,
    'minutes': minutes,
    'done': done,
    'doneDay': doneDay,
    'doneAt': doneAt,
    'createdAt': createdAt,
  };

  factory Task.fromJson(Map<String, dynamic> j) => Task(
    id: j['id'] as String,
    title: j['title'] as String,
    day: j['day'] as String,
    minutes: j['minutes'] as int?,
    done: j['done'] as bool,
    doneDay: j['doneDay'] as String?,
    doneAt: j['doneAt'] as int?,
    createdAt: j['createdAt'] as int?,
  );
}

class TaskStore extends ChangeNotifier {
  static const _storageKey = 'tasks_v2';
  static const _oldKey = 'days_v1';

  List<Task> _tasks = [];
  List<Task> _trash = [];
  final List<String> _history = []; // snapshots for undo
  late SharedPreferences _prefs;
  int _lastId = 0;

  Future<void> load() async {
    _prefs = await SharedPreferences.getInstance();
    final raw = _prefs.getString(_storageKey);
    if (raw != null) {
      _decode(raw);
      return;
    }
    // Bring across tasks saved by the previous version of the app.
    final old = _prefs.getString(_oldKey);
    if (old == null) return;
    (jsonDecode(old) as Map<String, dynamic>).forEach((key, value) {
      for (final e in value as List) {
        final j = e as Map<String, dynamic>;
        final done = j['done'] as bool;
        _tasks.add(Task(
          id: j['id'] as String,
          title: j['title'] as String,
          day: key,
          done: done,
          doneDay: done ? key : null,
        ));
      }
    });
  }

  String _encode() => jsonEncode({
    'tasks': [for (final t in _tasks) t.toJson()],
    'trash': [for (final t in _trash) t.toJson()],
  });

  void _decode(String raw) {
    final data = jsonDecode(raw) as Map<String, dynamic>;
    List<Task> read(String key) => (data[key] as List)
        .map((e) => Task.fromJson(e as Map<String, dynamic>))
        .toList();
    _tasks = read('tasks');
    _trash = read('trash');
  }

  void _commit() {
    _prefs.setString(_storageKey, _encode());
    notifyListeners();
  }

  /// Every change goes through here so that it can be undone.
  void _change(VoidCallback edit) {
    _history.add(_encode());
    if (_history.length > 30) _history.removeAt(0);
    edit();
    _commit();
  }

  String _newId() {
    _lastId = math.max(DateTime.now().microsecondsSinceEpoch, _lastId + 1);
    return _lastId.toString();
  }

  List<Task> get tasks => [..._tasks]..sort((a, b) => a.due.compareTo(b.due));
  List<Task> get trash => List.unmodifiable(_trash);
  bool get canUndo => _history.isNotEmpty;

  List<Task> tasksOn(DateTime d) {
    final key = dayKey(d);
    return tasks.where((t) => t.day == key).toList();
  }

  void add(String title, DateTime day, int? minutes) {
    final text = title.trim();
    if (text.isEmpty) return;
    _change(() => _tasks.add(
        Task(id: _newId(), title: text, day: dayKey(day), minutes: minutes)));
  }

  void update(String id, String title, DateTime day, int? minutes) {
    final text = title.trim();
    if (text.isEmpty || !_tasks.any((t) => t.id == id)) return;
    _change(() {
      final task = _tasks.firstWhere((t) => t.id == id);
      task.title = text;
      task.day = dayKey(day);
      task.minutes = minutes;
    });
  }

  void toggle(String id) {
    if (!_tasks.any((t) => t.id == id)) return;
    _change(() {
      final task = _tasks.firstWhere((t) => t.id == id);
      task.done = !task.done;
      final now = DateTime.now();
      task.doneDay = task.done ? dayKey(now) : null;
      task.doneAt = task.done ? now.millisecondsSinceEpoch : null;
    });
  }

  void duplicate(String id) {
    final i = _tasks.indexWhere((t) => t.id == id);
    if (i < 0) return;
    final t = _tasks[i];
    _change(() => _tasks.insert(i + 1,
        Task(id: _newId(), title: t.title, day: t.day, minutes: t.minutes)));
  }

  void delete(String id) {
    final i = _tasks.indexWhere((t) => t.id == id);
    if (i < 0) return;
    _change(() {
      _trash.insert(0, _tasks.removeAt(i));
      if (_trash.length > 100) _trash.removeLast();
    });
  }

  void restore(String id) {
    final i = _trash.indexWhere((t) => t.id == id);
    if (i < 0) return;
    _change(() => _tasks.add(_trash.removeAt(i)));
  }

  void undo() {
    if (_history.isEmpty) return;
    _decode(_history.removeLast());
    _commit();
  }

  /// 0–100, or null when no tasks were due that day.
  double? scoreOn(DateTime d) {
    final list = tasksOn(d);
    if (list.isEmpty) return null;
    return list.where((t) => t.done).length * 100 / list.length;
  }

  /// Average of every day up to today that has tasks.
  double get average {
    final today = dayKey(DateTime.now());
    final days = <String, List<Task>>{};
    for (final t in _tasks) {
      if (t.day.compareTo(today) <= 0) days.putIfAbsent(t.day, () => []).add(t);
    }
    return meanOf(days.values
        .map((l) => l.where((t) => t.done).length * 100 / l.length));
  }

  int get totalDone => _tasks.where((t) => t.done).length;

  int completedOn(DateTime d) {
    final key = dayKey(d);
    return _tasks.where((t) => t.doneDay == key).length;
  }

  /// Days in a row at 100%. Today only counts once it is complete.
  int get streak {
    var i = scoreOn(daysAgo(0)) == 100 ? 0 : 1;
    var count = 0;
    while (scoreOn(daysAgo(i)) == 100) {
      count++;
      i++;
    }
    return count;
  }
}

// ───────────────────────── Liquid glass ─────────────────────────

/// Completely clear glass: no fill and no frost, only the light on its edge.
/// It squashes and glows where touched. Always place it on a coloured box.
class Glass extends StatefulWidget {
  const Glass({
    super.key,
    required this.child,
    this.padding = EdgeInsets.zero,
    this.radius = 30,
  });

  final Widget child;
  final EdgeInsets padding;
  final double radius;

  @override
  State<Glass> createState() => _GlassState();
}

class _GlassState extends State<Glass> {
  Offset _touch = Offset.zero;
  bool _down = false;

  void _set(bool down, [Offset? at]) => setState(() {
    _down = down;
    if (at != null) _touch = at;
  });

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: (e) => _set(true, e.localPosition),
      onPointerUp: (_) => _set(false),
      onPointerCancel: (_) => _set(false),
      child: AnimatedScale(
        scale: _down ? 0.95 : 1,
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeOutBack,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(widget.radius),
          child: CustomPaint(
            foregroundPainter: RimPainter(widget.radius),
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                Positioned(
                  left: _touch.dx - 60,
                  top: _touch.dy - 60,
                  child: IgnorePointer(
                    child: AnimatedOpacity(
                      opacity: _down ? 1 : 0,
                      duration: const Duration(milliseconds: 250),
                      child: Container(
                        width: 120,
                        height: 120,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient:
                          RadialGradient(colors: [cream(0.45), cream(0)]),
                        ),
                      ),
                    ),
                  ),
                ),
                Padding(padding: widget.padding, child: widget.child),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The light catching the edge of the glass.
class RimPainter extends CustomPainter {
  RimPainter(this.radius);

  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(0.6);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(radius)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [cream(0.95), cream(0.12), cream(0.12), cream(0.65)],
          stops: const [0, 0.35, 0.65, 1],
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(RimPainter old) => old.radius != radius;
}

/// A clear glass button with an icon, a label, or both.
class GlassButton extends StatelessWidget {
  const GlassButton({
    super.key,
    this.icon,
    this.label,
    required this.tooltip,
    required this.onTap,
  });

  final IconData? icon;
  final String? label;
  final String tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final color = onTap == null ? cream(0.4) : kCream;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: onTap != null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Glass(
            padding: EdgeInsets.symmetric(
                horizontal: label == null ? 11 : 14, vertical: 11),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) Icon(icon, size: 20, color: color),
                if (icon != null && label != null) const SizedBox(width: 6),
                if (label != null)
                  Text(label!,
                      style: TextStyle(
                          color: color,
                          fontSize: 14,
                          fontWeight: FontWeight.w500)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A segmented control with a clear glass pill that springs between options.
class LiquidSwitch extends StatelessWidget {
  const LiquidSwitch({
    super.key,
    required this.labels,
    required this.index,
    required this.onChanged,
    this.icons,
    this.height = 36,
  });

  final List<String> labels;
  final List<IconData>? icons;
  final int index;
  final double height;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: Stack(
        children: [
          AnimatedAlign(
            alignment: Alignment(-1 + 2 * index / (labels.length - 1), 0),
            duration: const Duration(milliseconds: 500),
            curve: Curves.easeOutBack,
            child: FractionallySizedBox(
              widthFactor: 1 / labels.length,
              heightFactor: 1,
              child: Glass(
                radius: height / 2,
                child: const SizedBox.expand(),
              ),
            ),
          ),
          Row(
            children: [
              for (var i = 0; i < labels.length; i++)
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onChanged(i),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (icons != null)
                          Icon(icons![i],
                              size: 22,
                              color: i == index ? kCream : cream(0.6)),
                        Text(labels[i],
                            style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: i == index ? kCream : cream(0.6))),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

// ───────────────────────── Boxes and motion ─────────────────────────

/// A solid coloured box with no border.
class Box extends StatelessWidget {
  const Box({
    super.key,
    required this.color,
    required this.child,
    this.padding = const EdgeInsets.all(18),
    this.radius = 26,
  });

  final Color color;
  final Widget child;
  final EdgeInsets padding;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 350),
      padding: padding,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
        boxShadow: [
          BoxShadow(
            color: kBrown.withValues(alpha: 0.10),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: child,
    );
  }
}

/// Runs from 0 to 1 once, when the widget first appears.
class Grow extends StatelessWidget {
  const Grow({super.key, required this.builder, this.ms = 1100});

  final Widget Function(double t) builder;
  final int ms;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: ms),
      curve: Curves.easeOutCubic,
      builder: (context, t, _) => builder(t),
    );
  }
}

/// Springs a card up into place.
class Rise extends StatelessWidget {
  const Rise({super.key, required this.child, this.order = 0});

  final Widget child;
  final int order;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 1, end: 0),
      duration: Duration(milliseconds: 500 + order * 110),
      curve: Curves.easeOutBack,
      child: child,
      builder: (context, v, inner) => Transform.translate(
        offset: Offset(0, 40 * v),
        child: Transform.scale(scale: 1 - 0.06 * v, child: inner),
      ),
    );
  }
}

// ───────────────────────── App shell ─────────────────────────
class MyApp extends StatelessWidget {
  const MyApp({super.key, required this.store});

  final TaskStore store;

  @override
  Widget build(BuildContext context) {
    // Pickers, sheets and snack bars are brown boxes with cream text.
    const scheme = ColorScheme(
      brightness: Brightness.dark,
      primary: kClay,
      onPrimary: kCream,
      primaryContainer: kClay,
      onPrimaryContainer: kCream,
      secondary: kGreen,
      onSecondary: kCream,
      secondaryContainer: kClay,
      onSecondaryContainer: kCream,
      tertiary: kGreen,
      onTertiary: kCream,
      tertiaryContainer: kClay,
      onTertiaryContainer: kCream,
      error: kClay,
      onError: kCream,
      surface: kBrown,
      onSurface: kCream,
      onSurfaceVariant: kCream,
      surfaceContainerLowest: kBrown,
      surfaceContainerLow: kBrown,
      surfaceContainer: kBrown,
      surfaceContainerHigh: kBrown,
      surfaceContainerHighest: kBrown,
      outline: kCream,
      outlineVariant: kBrown,
      inverseSurface: kCream,
      onInverseSurface: kBrown,
      inversePrimary: kClay,
      shadow: kBrown,
      scrim: kBrown,
      surfaceTint: Colors.transparent,
    );

    return MaterialApp(
      title: 'Daily Tracker',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        fontFamily: kBodyFont,
        textTheme: const TextTheme(
          bodyLarge: TextStyle(fontWeight: FontWeight.w400, letterSpacing: 0),
          bodyMedium: TextStyle(fontWeight: FontWeight.w400, letterSpacing: 0),
        ),
        colorScheme: scheme,
        scaffoldBackgroundColor: kCanvas,
        dividerColor: kBorder.withValues(alpha: 0.55),
        cardTheme: CardThemeData(
          color: kCream,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: BorderSide(color: kBorder.withValues(alpha: 0.55)),
          ),
        ),
        splashColor: cream(0.15),
        highlightColor: cream(0.08),
        textSelectionTheme: TextSelectionThemeData(
          cursorColor: kCream,
          selectionColor: cream(0.35),
          selectionHandleColor: kCream,
        ),
        textButtonTheme: TextButtonThemeData(
          style: TextButton.styleFrom(
            foregroundColor: kCream,
            backgroundColor: Colors.transparent,
            side: BorderSide(color: cream(0.45)),
            shape: const StadiumBorder(),
          ),
        ),
        snackBarTheme: const SnackBarThemeData(
          backgroundColor: kBrown,
          contentTextStyle: TextStyle(color: kCream),
        ),
        bottomSheetTheme: BottomSheetThemeData(
          backgroundColor: kBrown,
          modalBarrierColor: kBrown.withValues(alpha: 0.55),
        ),
      ),
      home: LaunchGate(store: store),
    );
  }
}

/// Shows the burning flame while the app loads, then fades into the app.
class LaunchGate extends StatefulWidget {
  const LaunchGate({super.key, required this.store});

  final TaskStore store;

  @override
  State<LaunchGate> createState() => _LaunchGateState();
}

class _LaunchGateState extends State<LaunchGate> {
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await Future.wait([
      widget.store.load(),
      // Long enough to see the flame catch and burn.
      Future<void>.delayed(const Duration(milliseconds: 2200)),
    ]);
    if (mounted) setState(() => _ready = true);
  }

  @override
  Widget build(BuildContext context) {
    const style = SystemUiOverlayStyle.light;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: style.copyWith(
        statusBarColor: Colors.transparent,
        systemStatusBarContrastEnforced: false,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarDividerColor: Colors.transparent,
        systemNavigationBarContrastEnforced: false,
      ),
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 600),
        child: _ready
            ? HomePage(store: widget.store)
            : const SplashScreen(),
      ),
    );
  }
}

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with TickerProviderStateMixin {
  late final _burn = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1800))
    ..repeat();
  // The flame catching: it grows and flares once as the app opens.
  late final _ignite = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1200))
    ..forward();

  @override
  void dispose() {
    _burn.dispose();
    _ignite.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: kBrown,
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ScaleTransition(
              alignment: Alignment.bottomCenter,
              scale: Tween<double>(begin: 0.2, end: 1).animate(
                  CurvedAnimation(parent: _ignite, curve: Curves.easeOutBack)),
              child: RepaintBoundary(
                child: CustomPaint(
                  size: const Size(180, 225),
                  painter: FlamePainter(_burn, _ignite, 1),
                ),
              ),
            ),
            const SizedBox(height: 24),
            Text('DAILY TRACKER', style: heading(30)),
          ],
        ),
      ),
    );
  }
}

class _AmbientOrb extends StatelessWidget {
  const _AmbientOrb({required this.size, required this.color});
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color,
        boxShadow: [BoxShadow(color: color, blurRadius: 46, spreadRadius: 12)],
      ),
    ),
  );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.store});

  final TaskStore store;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  int _tab = 0;
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Keeps "time left", overdue tasks and the date up to date.
    _timer = Timer.periodic(
        const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) setState(() {});
  }

  @override
  void dispose() {
    _timer.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBody: true, // pages continue behind the clear bottom bar
      backgroundColor: kCanvas,
      body: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [kCanvas, Color(0xFF0D243C), kCanvasDeep],
            stops: [0.0, 0.55, 1.0],
          ),
        ),
        child: Stack(
          children: [
            const Positioned(
              top: -74, right: -54,
              child: _AmbientOrb(size: 220, color: Color(0x333979A8)),
            ),
            const Positioned(
              top: 270, left: -92,
              child: _AmbientOrb(size: 190, color: Color(0x2235689C)),
            ),
            ListenableBuilder(
              listenable: widget.store,
              builder: (context, _) => switch (_tab) {
                0 => TodayPage(store: widget.store),
                1 => NightPage(store: widget.store),
                _ => ProgressPage(store: widget.store),
              },
            ),
          ],
        ),
      ),
      bottomNavigationBar: SafeArea(
        minimum: const EdgeInsets.only(bottom: 12),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(36),
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 8, sigmaY: 8),
              child: Glass(
                radius: 36,
                padding: const EdgeInsets.all(6),
                child: LiquidSwitch(
                  height: 52,
                  labels: ['Today', dayPartNow().label, 'Progress'],
                  icons: [
                    Icons.check_circle_outline,
                    dayPartNow().icon,
                    Icons.insights_rounded,
                  ],
                  index: _tab,
                  onChanged: (i) => setState(() => _tab = i),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Keeps content clear of the status bar at the top and the tabs below.
EdgeInsets pagePadding(BuildContext context) {
  final safe = MediaQuery.paddingOf(context);
  return EdgeInsets.fromLTRB(22, safe.top + 22, 22, safe.bottom + 26);
}


// ───────────────────────── Illustrated day / night experience ─────────────────────────
class LandscapeHero extends StatefulWidget {
  const LandscapeHero({super.key, required this.part, required this.title,
    required this.subtitle, required this.percent, required this.streak,
    required this.date});
  final DayPart part;
  final String title, subtitle, date;
  final int percent, streak;

  @override
  State<LandscapeHero> createState() => _LandscapeHeroState();
}

class _LandscapeHeroState extends State<LandscapeHero> {
  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(30),
      child: SizedBox(
        height: 306,
        child: Stack(fit: StackFit.expand, children: [
          SkyScene(part: widget.part, ground: .89),
          DecoratedBox(decoration: BoxDecoration(gradient: LinearGradient(
              begin: Alignment.topCenter, end: Alignment.bottomCenter,
              colors: [Colors.black.withValues(alpha: .04), Colors.transparent,
                const Color(0xFF06152E).withValues(alpha: .38)],
              stops: const [0, .68, 1]))),
          Padding(padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(widget.date.toUpperCase(), style: TextStyle(color: Colors.white.withValues(alpha: .82),
                    fontSize: 10, letterSpacing: 1.1, fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
                AnimatedSwitcher(duration: const Duration(milliseconds: 700),
                    transitionBuilder: (child, a) => FadeTransition(opacity: a,
                        child: SlideTransition(position: Tween<Offset>(begin: const Offset(0, .12), end: Offset.zero).animate(a), child: child)),
                    child: Text(widget.title.toUpperCase(), key: ValueKey(widget.title), maxLines: 1,
                        overflow: TextOverflow.ellipsis, style: heading(37))),
                Text(widget.subtitle, maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w500,
                        shadows: [Shadow(color: Color(0xAA071A31), blurRadius: 8)])),
                const Spacer(),
                Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Text('${widget.percent}%', style: heading(39)),
                  const Spacer(),
                  const Icon(Icons.local_fire_department_rounded, color: Color(0xFFFFB45C), size: 25),
                  Text('${widget.streak}', style: heading(23)),
                ]),
              ])),
        ]),
      ),
    );
  }
}

// ───────────────────────── Morning, afternoon and night ─────────────────────────

/// Dawn 5–7am, morning 7am–12pm, afternoon 12–4pm,
/// evening 4–7pm, night the rest of the time.
enum DayPart { dawn, morning, afternoon, evening, night }

DayPart dayPartNow() {
  final hour = DateTime.now().hour;
  if (hour >= 5 && hour < 7) return DayPart.dawn;
  if (hour >= 7 && hour < 12) return DayPart.morning;
  if (hour >= 12 && hour < 16) return DayPart.afternoon;
  if (hour >= 16 && hour < 19) return DayPart.evening;
  return DayPart.night;
}

extension DayPartWords on DayPart {
  String get label => switch (this) {
    DayPart.dawn || DayPart.morning => 'Morning',
    DayPart.evening => 'Evening',
    DayPart.afternoon => 'Afternoon',
    DayPart.night => 'Night',
  };

  String get greeting => 'GOOD ${label.toUpperCase()}';

  IconData get icon => switch (this) {
    DayPart.dawn || DayPart.evening => Icons.wb_twilight_rounded,
    DayPart.morning => Icons.wb_sunny_outlined,
    DayPart.afternoon => Icons.wb_sunny_rounded,
    DayPart.night => Icons.nightlight_round,
  };

  String get subtitle => switch (this) {
    DayPart.dawn => 'Up early. Plan your day.',
    DayPart.morning => 'A fresh start. Pick your first task.',
    DayPart.evening => 'Finish strong before the sun sets.',
    DayPart.afternoon => 'Keep the momentum going.',
    DayPart.night => 'A little progress every day.',
  };

  String get allDone => switch (this) {
    DayPart.dawn => 'All clear. Enjoy the sunrise. 🌅',
    DayPart.morning => 'All clear. Enjoy your morning. 🌤️',
    DayPart.evening => 'Everything is done. Enjoy the sunset. 🌇',
    DayPart.afternoon => 'Everything is done. Enjoy your afternoon. ☀️',
    DayPart.night => 'Everything is done. Rest well tonight. 🌙',
  };
}

/// How far down the Today screen the ground sits (the percentage rests on it).
const kCampGround = 0.76;

/// The animated landscape: sky, mountains, and a camp beside the percentage.
class SkyScene extends StatefulWidget {
  const SkyScene({super.key, required this.part, this.ground = kCampGround});

  final DayPart part;

  /// Height of the ground, as a fraction of the scene.
  final double ground;

  @override
  State<SkyScene> createState() => _SkySceneState();
}

class _SkySceneState extends State<SkyScene> with TickerProviderStateMixin {
  // A clock in seconds, so every movement can run at its own natural pace.
  late final _clock = AnimationController(
      vsync: this, upperBound: 3600, duration: const Duration(hours: 1))
    ..repeat();
  late final _rise = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 2600))
    ..forward();

  @override
  void didUpdateWidget(SkyScene old) {
    super.didUpdateWidget(old);
    if (old.part != widget.part) _rise.forward(from: 0);
  }

  @override
  void dispose() {
    _clock.dispose();
    _rise.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(
      size: Size.infinite,
      painter: SkyPainter(widget.part, widget.ground, _clock, _rise),
    ),
  );
}

// ── Scene artwork ──
// Colours per time of day, in this order:
// far, peakLit, peakShade, peakEdge, snow, forestFar, forestMid, meadow, rockLit, rockShade, bush, pineDark, pineLit
const _dawnLand = [
  Color(0xFFB48FA8), Color(0xFFE3A58C), Color(0xFF7D6390), Color(0xFFFFD2A8), Color(0xFFFFE3CC), Color(0xFF6C5A7C), Color(0xFF423F66), Color(0xFF4A6A66), Color(0xFFA8857E), Color(0xFF6E5668), Color(0xFF3D5C5C), Color(0xFF232F4A), Color(0xFF3B4A62),
];
const _eveningLand = [
  Color(0xFFA9768C), Color(0xFFD98B70), Color(0xFF6B4C7C), Color(0xFFFFBE86), Color(0xFFFFD6B0), Color(0xFF5A4066), Color(0xFF35305A), Color(0xFF3F5C5E), Color(0xFF9A7670), Color(0xFF62485E), Color(0xFF365054), Color(0xFF1C2540), Color(0xFF33405A),
];
const _morningLand = [
  Color(0xFF8FAFD0), Color(0xFF9DBBD6), Color(0xFF5B7EA8), Color(0xFFC9DCEB), Color(0xFFFFF4EC), Color(0xFF456F8E), Color(0xFF2C5670), Color(0xFF3E7668), Color(0xFF9C97A0), Color(0xFF6A6878), Color(0xFF2E6660), Color(0xFF173F4E), Color(0xFF25606A),
];
const _afternoonLand = [
  Color(0xFF8DBFE3), Color(0xFF8FC3DD), Color(0xFF4C85B2), Color(0xFFCDEBF2), Color(0xFFFFFFFF), Color(0xFF3A7C96), Color(0xFF23607A), Color(0xFF3F8A6E), Color(0xFFA79F94), Color(0xFF716C68), Color(0xFF2C7560), Color(0xFF12454F), Color(0xFF1F6B66),
];
const _nightLand = [
  Color(0xFF2A578C), Color(0xFF6FA0C4), Color(0xFF33608F), Color(0xFFA8D2E4), Color(0xFFD8ECF7), Color(0xFF1C4668), Color(0xFF11324F), Color(0xFF1D5358), Color(0xFF6B6E78), Color(0xFF43475A), Color(0xFF16464E), Color(0xFF08202F), Color(0xFF123A45),
];

// Mountains and forests: (colour, [x as a fraction of width, height, ...]).
const _land = <(int, List<double>)>[
  (0, [0, 0, 0, 0.34, 0.08, 0.45, 0.17, 0.33, 0.27, 0.52, 0.36, 0.38, 0.47, 0.55, 0.56, 0.42, 0.66, 0.6, 0.8, 0.5, 0.9, 0.7, 1, 0.56, 1, 0]),
  (1, [0.26, 0, 0.342, 0.274, 0.375, 0.251, 0.433, 0.532, 0.459, 0.509, 0.515, 0.76, 0.532, 0.562, 0.548, 0.585, 0.596, 0.342, 0.624, 0.357, 0.7, 0]),
  (2, [0.515, 0.76, 0.532, 0.562, 0.548, 0.585, 0.596, 0.342, 0.624, 0.357, 0.7, 0, 0.536, 0, 0.504, 0.289, 0.52, 0.334]),
  (3, [0.515, 0.76, 0.476, 0.456, 0.428, 0.228, 0.471, 0.395, 0.495, 0.471]),
  (4, [0.515, 0.76, 0.459, 0.509, 0.478, 0.54, 0.486, 0.456, 0.506, 0.57, 0.514, 0.486, 0.52, 0.578, 0.532, 0.562]),
  (2, [0.404, 0.152, 0.447, 0.365, 0.452, 0.167, 0.428, 0, 0.375, 0]),
  (1, [0.76, 0, 0.835, 0.31, 0.866, 0.284, 0.918, 0.602, 0.943, 0.576, 0.97, 0.86, 1.018, 0.636, 1.038, 0.662, 1.095, 0.387, 1.129, 0.404, 1.22, 0]),
  (2, [0.97, 0.86, 1.018, 0.636, 1.038, 0.662, 1.095, 0.387, 1.129, 0.404, 1.22, 0, 1.023, 0, 0.985, 0.327, 1.004, 0.378]),
  (3, [0.97, 0.86, 0.958, 0.516, 0.914, 0.258, 0.954, 0.447, 0.976, 0.533]),
  (4, [0.97, 0.86, 0.943, 0.576, 0.96, 0.611, 0.967, 0.516, 0.976, 0.645, 0.997, 0.55, 1.004, 0.654, 1.018, 0.636]),
  (2, [0.892, 0.172, 0.932, 0.413, 0.936, 0.189, 0.914, 0, 0.866, 0]),
  (1, [0.44, 0, 0.515, 0.353, 0.546, 0.323, 0.598, 0.686, 0.623, 0.657, 0.695, 0.98, 0.698, 0.725, 0.718, 0.755, 0.775, 0.441, 0.809, 0.461, 0.9, 0]),
  (2, [0.695, 0.98, 0.698, 0.725, 0.718, 0.755, 0.775, 0.441, 0.809, 0.461, 0.9, 0, 0.703, 0, 0.665, 0.372, 0.684, 0.431]),
  (3, [0.695, 0.98, 0.638, 0.588, 0.594, 0.294, 0.634, 0.51, 0.656, 0.608]),
  (4, [0.695, 0.98, 0.623, 0.657, 0.64, 0.696, 0.647, 0.588, 0.674, 0.735, 0.677, 0.627, 0.684, 0.745, 0.698, 0.725]),
  (2, [0.572, 0.196, 0.612, 0.47, 0.616, 0.216, 0.594, 0, 0.546, 0]),
  (1, [0.62, 0, 0.681, 0.266, 0.706, 0.244, 0.75, 0.518, 0.769, 0.496, 0.82, 0.74, 0.835, 0.548, 0.853, 0.57, 0.906, 0.333, 0.936, 0.348, 1.02, 0]),
  (2, [0.82, 0.74, 0.835, 0.548, 0.853, 0.57, 0.906, 0.333, 0.936, 0.348, 1.02, 0, 0.84, 0, 0.804, 0.281, 0.822, 0.326]),
  (3, [0.82, 0.74, 0.782, 0.444, 0.746, 0.222, 0.778, 0.385, 0.796, 0.459]),
  (4, [0.82, 0.74, 0.769, 0.496, 0.784, 0.525, 0.789, 0.444, 0.808, 0.555, 0.815, 0.474, 0.822, 0.562, 0.835, 0.548]),
  (2, [0.728, 0.148, 0.76, 0.355, 0.764, 0.163, 0.746, 0, 0.706, 0]),
  (5, [-0.02, 0, -0.02, 0.27, 0, 0.27, 0.009, 0.31, 0.005, 0.306, 0.013, 0.336, 0.01, 0.333, 0.016, 0.359, 0.021, 0.333, 0.018, 0.336, 0.026, 0.306, 0.022, 0.31, 0.031, 0.27, 0.026, 0.264, 0.035, 0.313, 0.03, 0.308, 0.038, 0.345, 0.035, 0.34, 0.041, 0.373, 0.046, 0.34, 0.043, 0.345, 0.051, 0.308, 0.047, 0.313, 0.056, 0.264, 0.05, 0.258, 0.061, 0.304, 0.056, 0.299, 0.065, 0.334, 0.061, 0.33, 0.068, 0.36, 0.074, 0.33, 0.07, 0.334, 0.079, 0.299, 0.075, 0.304, 0.085, 0.258, 0.079, 0.252, 0.09, 0.285, 0.085, 0.281, 0.094, 0.306, 0.091, 0.303, 0.097, 0.325, 0.104, 0.303, 0.1, 0.306, 0.11, 0.281, 0.105, 0.285, 0.116, 0.252, 0.109, 0.245, 0.12, 0.277, 0.115, 0.273, 0.124, 0.298, 0.12, 0.295, 0.127, 0.317, 0.133, 0.295, 0.13, 0.298, 0.139, 0.273, 0.134, 0.277, 0.145, 0.245, 0.138, 0.238, 0.147, 0.271, 0.143, 0.267, 0.151, 0.293, 0.148, 0.29, 0.154, 0.312, 0.159, 0.29, 0.156, 0.293, 0.164, 0.267, 0.16, 0.271, 0.169, 0.238, 0.163, 0.232, 0.176, 0.275, 0.17, 0.27, 0.181, 0.303, 0.177, 0.299, 0.184, 0.327, 0.192, 0.299, 0.188, 0.303, 0.199, 0.27, 0.193, 0.275, 0.205, 0.232, 0.198, 0.224, 0.208, 0.259, 0.203, 0.255, 0.211, 0.281, 0.208, 0.278, 0.214, 0.301, 0.22, 0.278, 0.217, 0.281, 0.225, 0.255, 0.221, 0.259, 0.23, 0.224, 0.224, 0.218, 0.238, 0.266, 0.231, 0.261, 0.243, 0.297, 0.239, 0.293, 0.246, 0.325, 0.254, 0.293, 0.25, 0.297, 0.261, 0.261, 0.255, 0.266, 0.269, 0.218, 0.261, 0.209, 0.271, 0.256, 0.266, 0.251, 0.275, 0.287, 0.272, 0.282, 0.278, 0.314, 0.285, 0.282, 0.281, 0.287, 0.29, 0.251, 0.285, 0.256, 0.296, 0.209, 0.289, 0.202, 0.298, 0.26, 0.294, 0.254, 0.302, 0.298, 0.299, 0.292, 0.304, 0.331, 0.31, 0.292, 0.307, 0.298, 0.314, 0.254, 0.31, 0.26, 0.319, 0.202, 0.314, 0.197, 0.324, 0.251, 0.319, 0.245, 0.328, 0.287, 0.324, 0.282, 0.33, 0.318, 0.337, 0.282, 0.333, 0.287, 0.342, 0.245, 0.337, 0.251, 0.347, 0.197, 0.341, 0.19, 0.35, 0.226, 0.346, 0.222, 0.354, 0.248, 0.351, 0.245, 0.357, 0.269, 0.362, 0.245, 0.359, 0.248, 0.367, 0.222, 0.363, 0.226, 0.372, 0.19, 0.366, 0.184, 0.379, 0.224, 0.373, 0.219, 0.384, 0.25, 0.38, 0.246, 0.387, 0.273, 0.395, 0.246, 0.391, 0.25, 0.402, 0.219, 0.396, 0.224, 0.408, 0.184, 0.401, 0.176, 0.412, 0.212, 0.407, 0.208, 0.417, 0.236, 0.413, 0.232, 0.42, 0.257, 0.427, 0.232, 0.423, 0.236, 0.433, 0.208, 0.428, 0.212, 0.439, 0.176, 0.432, 0.168, 0.443, 0.217, 0.438, 0.212, 0.447, 0.248, 0.443, 0.244, 0.45, 0.277, 0.456, 0.244, 0.452, 0.248, 0.461, 0.212, 0.457, 0.217, 0.467, 0.168, 0.461, 0.161, 0.47, 0.208, 0.466, 0.203, 0.473, 0.238, 0.47, 0.233, 0.476, 0.264, 0.481, 0.233, 0.478, 0.238, 0.486, 0.203, 0.482, 0.208, 0.491, 0.161, 0.485, 0.156, 0.495, 0.189, 0.49, 0.185, 0.499, 0.21, 0.495, 0.207, 0.501, 0.229, 0.507, 0.207, 0.504, 0.21, 0.512, 0.185, 0.508, 0.189, 0.517, 0.156, 0.512, 0.149, 0.522, 0.199, 0.517, 0.194, 0.527, 0.231, 0.523, 0.227, 0.529, 0.26, 0.536, 0.227, 0.532, 0.231, 0.542, 0.194, 0.537, 0.199, 0.547, 0.149, 0.541, 0.142, 0.552, 0.182, 0.547, 0.178, 0.557, 0.208, 0.553, 0.204, 0.56, 0.231, 0.567, 0.204, 0.563, 0.208, 0.573, 0.178, 0.568, 0.182, 0.579, 0.142, 0.572, 0.147, 0.582, 0.191, 0.578, 0.186, 0.586, 0.219, 0.583, 0.215, 0.589, 0.244, 0.595, 0.215, 0.592, 0.219, 0.601, 0.186, 0.596, 0.191, 0.606, 0.147, 0.6, 0.155, 0.612, 0.208, 0.606, 0.202, 0.617, 0.242, 0.613, 0.238, 0.62, 0.273, 0.627, 0.238, 0.623, 0.242, 0.634, 0.202, 0.628, 0.208, 0.64, 0.155, 0.633, 0.165, 0.644, 0.203, 0.639, 0.199, 0.649, 0.228, 0.645, 0.224, 0.652, 0.25, 0.659, 0.224, 0.655, 0.228, 0.665, 0.199, 0.659, 0.203, 0.671, 0.165, 0.664, 0.175, 0.677, 0.22, 0.671, 0.215, 0.682, 0.25, 0.678, 0.246, 0.685, 0.276, 0.693, 0.246, 0.689, 0.25, 0.7, 0.215, 0.694, 0.22, 0.707, 0.175, 0.699, 0.185, 0.709, 0.237, 0.705, 0.231, 0.713, 0.27, 0.71, 0.265, 0.716, 0.299, 0.722, 0.265, 0.719, 0.27, 0.727, 0.231, 0.723, 0.237, 0.733, 0.185, 0.727, 0.194, 0.736, 0.252, 0.732, 0.245, 0.74, 0.289, 0.736, 0.284, 0.742, 0.323, 0.748, 0.284, 0.744, 0.289, 0.752, 0.245, 0.748, 0.252, 0.757, 0.194, 0.752, 0.201, 0.764, 0.244, 0.758, 0.239, 0.769, 0.272, 0.765, 0.268, 0.772, 0.297, 0.78, 0.268, 0.776, 0.272, 0.786, 0.239, 0.781, 0.244, 0.793, 0.201, 0.786, 0.212, 0.797, 0.248, 0.791, 0.244, 0.801, 0.271, 0.797, 0.268, 0.804, 0.291, 0.81, 0.268, 0.807, 0.271, 0.816, 0.244, 0.811, 0.248, 0.822, 0.212, 0.816, 0.225, 0.828, 0.257, 0.822, 0.254, 0.832, 0.278, 0.828, 0.275, 0.835, 0.297, 0.843, 0.275, 0.839, 0.278, 0.849, 0.254, 0.843, 0.257, 0.855, 0.225, 0.848, 0.238, 0.86, 0.29, 0.854, 0.284, 0.864, 0.324, 0.86, 0.319, 0.867, 0.354, 0.874, 0.319, 0.87, 0.324, 0.88, 0.284, 0.875, 0.29, 0.886, 0.238, 0.879, 0.251, 0.89, 0.306, 0.885, 0.3, 0.894, 0.341, 0.89, 0.336, 0.896, 0.373, 0.902, 0.336, 0.899, 0.341, 0.908, 0.3, 0.903, 0.306, 0.913, 0.251, 0.907, 0.262, 0.919, 0.312, 0.913, 0.307, 0.923, 0.345, 0.919, 0.34, 0.926, 0.374, 0.933, 0.34, 0.929, 0.345, 0.939, 0.307, 0.934, 0.312, 0.946, 0.262, 0.939, 0.275, 0.95, 0.322, 0.944, 0.317, 0.954, 0.352, 0.95, 0.348, 0.957, 0.38, 0.963, 0.348, 0.96, 0.352, 0.969, 0.317, 0.964, 0.322, 0.975, 0.275, 0.968, 0.287, 0.982, 0.341, 0.975, 0.335, 0.987, 0.376, 0.982, 0.371, 0.99, 0.407, 0.998, 0.371, 0.994, 0.376, 1.005, 0.335, 0.999, 0.341, 1.012, 0.287, 1.004, 0.3, 1.016, 0.344, 1.011, 0.339, 1.021, 0.373, 1.017, 0.369, 1.024, 0.398, 1.031, 0.369, 1.027, 0.373, 1.038, 0.339, 1.032, 0.344, 1.044, 0.3, 1.04, 0.3, 1.04, 0]),
  (6, [-0.02, 0, -0.02, 0.15, 0, 0.15, 0.017, 0.193, 0.009, 0.188, 0.024, 0.22, 0.019, 0.216, 0.029, 0.245, 0.039, 0.216, 0.034, 0.22, 0.049, 0.188, 0.041, 0.193, 0.058, 0.15, 0.048, 0.137, 0.067, 0.2, 0.058, 0.193, 0.075, 0.242, 0.068, 0.236, 0.08, 0.278, 0.092, 0.236, 0.085, 0.242, 0.102, 0.193, 0.093, 0.2, 0.112, 0.137, 0.101, 0.122, 0.115, 0.192, 0.108, 0.184, 0.121, 0.237, 0.116, 0.231, 0.125, 0.278, 0.134, 0.231, 0.129, 0.237, 0.141, 0.184, 0.135, 0.192, 0.149, 0.122, 0.14, 0.111, 0.157, 0.165, 0.149, 0.159, 0.164, 0.2, 0.159, 0.195, 0.169, 0.232, 0.179, 0.195, 0.174, 0.2, 0.188, 0.159, 0.18, 0.165, 0.198, 0.111, 0.187, 0.098, 0.203, 0.139, 0.196, 0.134, 0.209, 0.166, 0.204, 0.162, 0.213, 0.189, 0.223, 0.162, 0.218, 0.166, 0.231, 0.134, 0.224, 0.139, 0.24, 0.098, 0.23, 0.086, 0.244, 0.132, 0.237, 0.127, 0.249, 0.162, 0.244, 0.158, 0.252, 0.189, 0.26, 0.158, 0.256, 0.162, 0.267, 0.127, 0.261, 0.132, 0.275, 0.086, 0.267, 0.077, 0.284, 0.119, 0.276, 0.115, 0.292, 0.147, 0.286, 0.143, 0.296, 0.171, 0.307, 0.143, 0.301, 0.147, 0.317, 0.115, 0.308, 0.119, 0.326, 0.077, 0.315, 0.067, 0.33, 0.112, 0.323, 0.107, 0.335, 0.141, 0.331, 0.137, 0.339, 0.167, 0.348, 0.137, 0.343, 0.141, 0.355, 0.107, 0.349, 0.112, 0.363, 0.067, 0.354, 0.059, 0.373, 0.114, 0.364, 0.108, 0.38, 0.149, 0.374, 0.144, 0.385, 0.18, 0.396, 0.144, 0.39, 0.149, 0.406, 0.108, 0.398, 0.114, 0.416, 0.059, 0.405, 0.049, 0.421, 0.092, 0.413, 0.088, 0.427, 0.12, 0.422, 0.116, 0.431, 0.145, 0.441, 0.116, 0.435, 0.12, 0.449, 0.088, 0.442, 0.092, 0.457, 0.049, 0.448, 0.04, 0.467, 0.101, 0.458, 0.094, 0.474, 0.14, 0.468, 0.134, 0.479, 0.174, 0.49, 0.134, 0.484, 0.14, 0.5, 0.094, 0.491, 0.101, 0.51, 0.04, 0.499, 0.03, 0.517, 0.1, 0.509, 0.092, 0.525, 0.145, 0.519, 0.139, 0.53, 0.186, 0.541, 0.139, 0.535, 0.145, 0.551, 0.092, 0.542, 0.1, 0.561, 0.03, 0.55, 0.036, 0.565, 0.086, 0.558, 0.081, 0.571, 0.119, 0.566, 0.115, 0.575, 0.148, 0.585, 0.115, 0.579, 0.119, 0.593, 0.081, 0.586, 0.086, 0.601, 0.036, 0.592, 0.041, 0.61, 0.094, 0.602, 0.088, 0.618, 0.129, 0.612, 0.124, 0.623, 0.16, 0.634, 0.124, 0.628, 0.129, 0.644, 0.088, 0.635, 0.094, 0.654, 0.041, 0.643, 0.047, 0.656, 0.122, 0.65, 0.114, 0.662, 0.17, 0.657, 0.164, 0.665, 0.214, 0.673, 0.164, 0.669, 0.17, 0.681, 0.114, 0.674, 0.122, 0.688, 0.047, 0.68, 0.052, 0.694, 0.098, 0.687, 0.093, 0.7, 0.129, 0.695, 0.124, 0.703, 0.156, 0.712, 0.124, 0.707, 0.129, 0.719, 0.093, 0.713, 0.098, 0.727, 0.052, 0.718, 0.056, 0.734, 0.105, 0.727, 0.1, 0.741, 0.137, 0.735, 0.132, 0.745, 0.165, 0.754, 0.132, 0.749, 0.137, 0.763, 0.1, 0.755, 0.105, 0.771, 0.056, 0.762, 0.064, 0.776, 0.125, 0.769, 0.119, 0.782, 0.165, 0.777, 0.16, 0.786, 0.201, 0.794, 0.16, 0.789, 0.165, 0.802, 0.119, 0.795, 0.125, 0.81, 0.064, 0.801, 0.076, 0.816, 0.117, 0.809, 0.112, 0.823, 0.143, 0.817, 0.14, 0.827, 0.167, 0.836, 0.14, 0.831, 0.143, 0.844, 0.112, 0.837, 0.117, 0.852, 0.076, 0.843, 0.09, 0.86, 0.144, 0.852, 0.138, 0.866, 0.178, 0.861, 0.173, 0.87, 0.209, 0.88, 0.173, 0.875, 0.178, 0.889, 0.138, 0.881, 0.144, 0.898, 0.09, 0.888, 0.104, 0.905, 0.179, 0.897, 0.171, 0.912, 0.227, 0.907, 0.221, 0.917, 0.27, 0.927, 0.221, 0.922, 0.227, 0.937, 0.171, 0.928, 0.179, 0.946, 0.104, 0.935, 0.119, 0.952, 0.178, 0.944, 0.172, 0.959, 0.216, 0.953, 0.211, 0.963, 0.251, 0.974, 0.211, 0.968, 0.216, 0.982, 0.172, 0.975, 0.178, 0.991, 0.119, 0.981, 0.134, 0.994, 0.199, 0.988, 0.192, 0.999, 0.241, 0.995, 0.235, 1.003, 0.278, 1.011, 0.235, 1.006, 0.241, 1.017, 0.192, 1.011, 0.199, 1.024, 0.134, 1.017, 0.14, 1.034, 0.213, 1.026, 0.205, 1.042, 0.26, 1.036, 0.253, 1.046, 0.302, 1.057, 0.253, 1.051, 0.26, 1.067, 0.205, 1.058, 0.213, 1.076, 0.14, 1.04, 0.14, 1.04, 0]),
];

// The tent, in pixels around the point where it stands.
const _tentShapes = <(Color, List<double>)>[
  (Color(0xFFB8862F), [-62, 0, -30, -52, 16, -66, -6, 0]),
  (Color(0xFFE0AC3C), [-56, -4, -28, -49, 12, -61, -12, -4]),
  (Color(0xFFF6C750), [16, -66, 52, 0, -6, 0]),
  (Color(0xFF5A3A22), [16, -52, 36, 0, 2, 0]),
  (Color(0xFFFFE08A), [16, -52, 21, 0, 2, 0]),
  (Color(0xFFD9A238), [16, -52, 36, 0, 48, -2, 30, -24]),
  (Color(0xFFFFDD7A), [-30, -52, 16, -66, 17, -63, -29, -49]),
];

// Framing pines: (x, offset from ground, height, sway delay).
const _pines = <(double, double, double, double)>[
  (0.03, 8.0, 0.92, 0.0),
  (0.14, 4.0, 0.58, 1.7),
  (0.24, -2.0, 0.3, 0.8),
  (0.9, 2.0, 0.5, 3.1),
  (0.99, 10.0, 0.8, 4.4),
];

const _bushes = <(double, double, double)>[
  (0.02, 20.0, 17.0),
  (0.1, 27.0, 12.0),
  (0.31, 6.0, 9.0),
  (0.95, 30.0, 20.0),
  (0.86, 40.0, 12.0),
];
const _tufts = <(double, double)>[
  (0.07, 48.0),
  (0.19, 36.0),
  (0.34, 28.0),
  (0.44, 52.0),
  (0.58, 34.0),
  (0.66, 58.0),
  (0.79, 62.0),
  (0.91, 70.0),
  (0.27, 70.0),
  (0.52, 80.0),
];

class SkyPainter extends CustomPainter {
  SkyPainter(this.part, this.ground, this.clock, this.rise)
      : super(repaint: Listenable.merge([clock, rise]));

  final DayPart part;
  final double ground;
  final Animation<double> clock;
  final Animation<double> rise;

  bool get night => part == DayPart.night;

  /// Sunrise and sunset: a big orange sun close to the mountains.
  bool get lowSun => part == DayPart.dawn || part == DayPart.evening;

  @override
  void paint(Canvas canvas, Size size) {
    final time = clock.value;
    final gy = size.height * ground;
    final colors = switch (part) {
      DayPart.dawn => _dawnLand,
      DayPart.evening => _eveningLand,
      DayPart.morning => _morningLand,
      DayPart.afternoon => _afternoonLand,
      DayPart.night => _nightLand,
    };

    _sky(canvas, size);
    if (night) {
      _stars(canvas, size, time);
      _moon(canvas, size, time);
      _clouds(canvas, size, time);
    } else {
      _sun(canvas, size, time);
      _clouds(canvas, size, time);
      if (part != DayPart.afternoon) _birds(canvas, size, time);
    }
    _mountains(canvas, size, gy, colors);
    _meadow(canvas, size, gy, colors);
    _foliage(canvas, size, gy, colors, time);
    for (final (x, off, tall, lag) in _pines) {
      _pine(canvas, Offset(size.width * x, gy + off), tall * _tall(size),
          math.sin(time * 1.1 + lag) * 2.2, colors);
    }

    // The camp, scaled down in the small card.
    final k = math.min(1.0, size.width / 390) * (size.height < 420 ? .8 : 1);
    _tent(canvas, Offset(size.width * .50, gy), k, time);
    canvas.save();
    canvas.translate(size.width * .72, gy - 2);
    canvas.scale(k * 1.15);
    _campfire(canvas, Offset.zero, time);
    canvas.restore();
  }

  /// The unit that mountain and tree heights are measured in.
  double _tall(Size size) => math.min(size.height * .40, 300.0);

  Path _shape(List<double> xy, Offset Function(double x, double y) place) {
    final path = Path();
    for (var i = 0; i < xy.length; i += 2) {
      final p = place(xy[i], xy[i + 1]);
      i == 0 ? path.moveTo(p.dx, p.dy) : path.lineTo(p.dx, p.dy);
    }
    return path..close();
  }

  Paint _soft(Color color, double blur) => Paint()
    ..color = color
    ..maskFilter = MaskFilter.blur(BlurStyle.normal, blur);

  void _glow(Canvas canvas, Offset at, double radius, Color color) {
    canvas.drawCircle(
      at,
      radius,
      Paint()
        ..shader = RadialGradient(
          colors: [color, color.withValues(alpha: 0)],
        ).createShader(Rect.fromCircle(center: at, radius: radius)),
    );
  }

  void _sky(Canvas canvas, Size size) {
    final colors = switch (part) {
      DayPart.dawn => const [
        Color(0xFF33548C), Color(0xFFC98BA0), Color(0xFFFFB469)
      ],
      DayPart.evening => const [
        Color(0xFF2A3F78), Color(0xFFB4647F), Color(0xFFFF9347)
      ],
      DayPart.morning => const [
        Color(0xFF3B6EA5), Color(0xFF9CC3DE), Color(0xFFFFD2A6)
      ],
      DayPart.afternoon => const [
        Color(0xFF1C63AE), Color(0xFF58A2DC), Color(0xFFCDE7F2)
      ],
      DayPart.night => const [
        Color(0xFF07193C), Color(0xFF12417A), Color(0xFF3A7FB4)
      ],
    };
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: colors,
          stops: [0, ground * .55, ground],
        ).createShader(Offset.zero & size),
    );
  }

  /// Where the sun or moon sits. It rises or sinks gently into place.
  Offset _orb(Size size, double time) {
    final arrive = Curves.easeOutCubic.transform(rise.value);
    final float = math.sin(time * .5) * 2;

    if (lowSun) {
      // Low in the dip of the mountains: rising at dawn, setting at dusk.
      final dawn = part == DayPart.dawn;
      final travel = (1 - arrive) * _tall(size) * (dawn ? .30 : -.30);
      return Offset(
        size.width * (dawn ? .31 : .35),
        size.height * ground - _tall(size) * .50 + travel + float,
      );
    }

    final rest = switch (part) {
      DayPart.morning => .33,
      DayPart.afternoon => .19,
      _ => .22,
    };
    // In the small card, sit lower so it never hides behind the greeting.
    final y = size.height < 420 ? .45 : rest;
    return Offset(
      size.width * .78,
      size.height * (y + (1 - arrive) * .28) + float,
    );
  }

  void _sun(Canvas canvas, Size size, double time) {
    final at = _orb(size, time);
    final morning = part == DayPart.morning;
    final r = math.min(
        lowSun
            ? 36.0
            : morning
            ? 34.0
            : 29.0,
        size.height * .09);
    final warm = lowSun
        ? const Color(0xFFFF7A1F)
        : morning
        ? const Color(0xFFFFB066)
        : const Color(0xFFFFD978);
    final breathe = 1 + .04 * math.sin(time * 1.3);

    // A wide haze, then a brighter halo close to the disc.
    _glow(canvas, at, r * 5.2 * breathe, warm.withValues(alpha: .35));
    _glow(canvas, at, r * 2.3 * breathe, warm.withValues(alpha: .65));

    // Soft beams that turn very slowly and fade into the sky.
    final beam = Paint()
      ..shader = RadialGradient(
        colors: [
          Colors.white.withValues(alpha: .24),
          Colors.white.withValues(alpha: 0),
        ],
      ).createShader(Rect.fromCircle(center: at, radius: r * 4.2));
    for (var i = 0; i < 9; i++) {
      final angle = i * math.pi * 2 / 9 + time * .05;
      final spread = .07 + .035 * math.sin(time * .7 + i * 2);
      final length = r * (3.2 + .8 * math.sin(time * .9 + i));
      canvas.drawPath(
        Path()
          ..moveTo(at.dx, at.dy)
          ..lineTo(at.dx + math.cos(angle - spread) * length,
              at.dy + math.sin(angle - spread) * length)
          ..lineTo(at.dx + math.cos(angle + spread) * length,
              at.dy + math.sin(angle + spread) * length)
          ..close(),
        beam,
      );
    }

    // The disc: white-hot in the middle, golden at the rim.
    canvas.drawCircle(
      at,
      r,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-.25, -.3),
          colors: [
            lowSun ? const Color(0xFFFFD27A) : const Color(0xFFFFFDF2),
            lowSun ? const Color(0xFFFF9E36) : const Color(0xFFFFE9A3),
            warm,
          ],
          stops: const [0, .55, 1],
        ).createShader(Rect.fromCircle(center: at, radius: r)),
    );
  }

  void _moon(Canvas canvas, Size size, double time) {
    final at = _orb(size, time);
    final r = math.min(29.0, size.height * .078);
    _glow(canvas, at, r * 4.0, const Color(0x55CFE3FF));
    final bounds = Rect.fromCircle(center: at, radius: r);
    // Full illuminated lunar disc with a natural cool-white tonal gradient.
    canvas.drawCircle(
      at,
      r,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(-.30, -.34),
          radius: .95,
          colors: const [
            Color(0xFFFFFEF4),
            Color(0xFFE9EDF0),
            Color(0xFFB9C8D8),
          ],
          stops: const [0, .68, 1],
        ).createShader(bounds),
    );
    // Subtle lunar maria and crater shadows, clipped to the disc.
    canvas.save();
    canvas.clipPath(Path()..addOval(bounds));
    final maria = Paint()..color = const Color(0xFF8D9EAF).withValues(alpha: .15);
    canvas.drawOval(Rect.fromCenter(center: at.translate(-r * .25, -r * .22),
        width: r * .62, height: r * .30), maria);
    canvas.drawOval(Rect.fromCenter(center: at.translate(r * .34, r * .18),
        width: r * .48, height: r * .24), maria);
    canvas.drawOval(Rect.fromCenter(center: at.translate(-r * .38, r * .43),
        width: r * .25, height: r * .13), maria);
    final craters = <(double, double, double)>[
      (-.48, -.08, .10), (-.12, -.48, .075), (.28, -.35, .12),
      (.48, .02, .075), (.08, .30, .09), (-.30, .40, .065),
      (.36, .48, .055), (-.05, .08, .045),
    ];
    for (final (x, y, scale) in craters) {
      final c = at.translate(x * r, y * r);
      final cr = r * scale;
      canvas.drawCircle(c, cr, Paint()..color = const Color(0xFF7D8D9D).withValues(alpha: .18));
      canvas.drawCircle(c.translate(-cr * .18, -cr * .2), cr * .68,
          Paint()..color = const Color(0xFFFFFFFF).withValues(alpha: .20));
    }
    canvas.restore();
    canvas.drawCircle(at, r, Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = .8
      ..color = const Color(0xFFEAF3FA).withValues(alpha: .55));
  }

  void _stars(Canvas canvas, Size size, double time) {
    for (var i = 0; i < 130; i++) {
      final x = (i * 97.0 + 31 * (i % 7) + i * i * 3.7) % size.width;
      final y = (i * 53.0 + 13 * (i % 5) + i * i * 1.9) % (size.height * ground * .72);
      final glow = .5 + .5 * math.sin(time * (.8 + (i % 7) * .23) + i * 1.9);
      canvas.drawCircle(
        Offset(x, y),
        (i % 9 == 0 ? 1.6 : .8) * (.8 + .3 * glow),
        Paint()..color = Colors.white.withValues(alpha: .2 + .65 * glow),
      );
    }

    // A shooting star now and then.
    final s = time % 9;
    if (s < .9) {
      final p = Curves.easeIn.transform(s / .9);
      final head = Offset(
          size.width * (.12 + .46 * p), size.height * (.06 + .12 * p));
      final tail = head - const Offset(46, 12);
      canvas.drawLine(
        tail,
        head,
        Paint()
          ..strokeWidth = 1.5
          ..strokeCap = StrokeCap.round
          ..shader = LinearGradient(colors: [
            Colors.white.withValues(alpha: 0),
            Colors.white.withValues(alpha: math.sin(s / .9 * math.pi)),
          ]).createShader(Rect.fromPoints(tail, head)),
      );
    }
  }

  void _clouds(Canvas canvas, Size size, double time) {
    // (height, size, speed in pixels per second, strength)
    for (final (i, c) in [
      (.20, .75, 5.0, .55),
      (.30, 1.10, 9.0, .80),
      (.42, .60, 3.5, .45),
      (.12, .55, 6.5, .40),
    ].indexed) {
      final (h, scale, speed, alpha) = c;
      final span = size.width + 220;
      final x = (i * 137.0 + time * speed) % span - 110;
      final y = size.height * h + math.sin(time * .3 + i) * 2;
      final paint = _soft(
          night
              ? const Color(0xFF6E9BD0).withValues(alpha: alpha * .28)
              : lowSun
              ? const Color(0xFFFFC4A0).withValues(alpha: alpha * .75)
              : Colors.white.withValues(alpha: alpha),
          5 * scale);
      final path = Path();
      for (final (dx, dy, r) in [
        (0.0, 0.0, 17.0),
        (22.0, -10.0, 23.0),
        (48.0, -4.0, 19.0),
        (70.0, 2.0, 13.0),
        (30.0, 5.0, 18.0),
      ]) {
        path.addOval(Rect.fromCircle(
            center: Offset(x + dx * scale, y + dy * scale),
            radius: r * scale));
      }
      canvas.drawPath(path, paint);
    }
  }

  void _birds(Canvas canvas, Size size, double time) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..color = const Color(0xCC173858);
    for (var i = 0; i < 4; i++) {
      final span = size.width + 120;
      final x = (time * 24 - i * 22 - (i % 2) * 9) % span - 60;
      final y = size.height * .27 +
          i * 9 + math.sin(time * .8 + i * 1.3) * 7;
      // Flap for a while, then glide, as real birds do.
      final effort = math.max(0.0, math.sin(time * .9 + i));
      final wing = 1.5 + math.sin(time * 9 + i * 1.4) * 4.5 * effort;
      canvas.drawPath(
        Path()
          ..moveTo(x - 8, y - wing)
          ..quadraticBezierTo(x - 4, y - 3, x, y)
          ..quadraticBezierTo(x + 4, y - 3, x + 8, y - wing),
        paint,
      );
    }
  }

  /// Broad, softly blended mountain ridges with layered snow and shade.
  void _mountains(Canvas canvas, Size size, double gy, List<Color> colors) {
    final tall = _tall(size) * 1.32; // 50% taller than the previous mountain scale.
    for (final (role, xy) in _land) {
      final points = <Offset>[];
      for (var i = 0; i < xy.length; i += 2) {
        points.add(Offset(xy[i] * size.width, gy - xy[i + 1] * tall));
      }
      if (points.length < 3) continue;
      final path = Path()..moveTo(points.first.dx, points.first.dy);
      // Quadratic transitions soften the narrow polygon peaks into wider ridges.
      for (var i = 1; i < points.length; i++) {
        final current = points[i];
        final next = points[(i + 1) % points.length];
        final mid = Offset((current.dx + next.dx) / 2,
            (current.dy + next.dy) / 2);
        path.quadraticBezierTo(current.dx, current.dy, mid.dx, mid.dy);
      }
      path.close();
      canvas.drawPath(path, Paint()..color = colors[role]);
    }
  }

  void _meadow(Canvas canvas, Size size, double gy, List<Color> colors) {
    final w = size.width;
    final meadow = Path()
      ..moveTo(0, gy - 8)
      ..lineTo(w * .25, gy - 12)
      ..lineTo(w * .5, gy + 1)
      ..lineTo(w * .75, gy - 6)
      ..lineTo(w, gy - 10)
      ..lineTo(w, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(meadow, Paint()..color = colors[7]);
    final deep = night ? const Color(0xFF0A2138) : const Color(0xFF143B52);
    final area = Rect.fromLTRB(0, gy, w, size.height);
    canvas.drawRect(
      area,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [deep.withValues(alpha: 0), deep],
        ).createShader(area),
    );
  }

  /// Bushes, swaying grass and rocks.
  void _foliage(Canvas canvas, Size size, double gy, List<Color> colors,
      double time) {
    final w = size.width;
    final bush = Paint()..color = colors[10];
    for (final (x, y, r) in _bushes) {
      for (final (dx, dy, m) in const [
        (0.0, 0.0, 1.0),
        (-.8, .25, .72),
        (.8, .28, .68),
        (-.3, -.45, .66),
        (.42, -.38, .6),
      ]) {
        canvas.drawCircle(Offset(w * x + dx * r, gy + y + dy * r), r * m, bush);
      }
    }
    for (final (x, y) in _tufts) {
      final base = Offset(w * x, gy + y);
      final lean = math.sin(time * 1.7 + x * 20) * 1.6;
      for (final (dx, h) in const [(-5.0, 7.0), (0.0, 11.0), (5.0, 8.0)]) {
        canvas.drawPath(
          Path()
            ..moveTo(base.dx + dx * .5 - 2, base.dy)
            ..lineTo(base.dx + dx + lean, base.dy - h)
            ..lineTo(base.dx + dx * .5 + 2, base.dy)
            ..close(),
          bush,
        );
      }
    }

    void rock(double cx, double by, double rw, double h) {
      canvas.drawPath(
        Path()
          ..moveTo(cx - rw / 2, by)
          ..lineTo(cx - rw * .38, by - h * .6)
          ..lineTo(cx - rw * .08, by - h)
          ..lineTo(cx + rw * .22, by - h * .82)
          ..lineTo(cx + rw / 2, by - h * .18)
          ..lineTo(cx + rw * .46, by)
          ..close(),
        Paint()..color = colors[8],
      );
      canvas.drawPath(
        Path()
          ..moveTo(cx - rw * .08, by - h)
          ..lineTo(cx + rw * .22, by - h * .82)
          ..lineTo(cx + rw / 2, by - h * .18)
          ..lineTo(cx + rw * .46, by)
          ..lineTo(cx + rw * .04, by)
          ..lineTo(cx + rw * .14, by - h * .5)
          ..close(),
        Paint()..color = colors[9],
      );
    }

    rock(w * .93, gy + 22, 70, 32);
    rock(w * .84, gy + 25, 38, 17);
    rock(w * .33, gy + 18, 26, 12);
  }

  /// A tall pine with ragged branches, lit from one side. The top sways most.
  void _pine(Canvas canvas, Offset foot, double h, double sway,
      List<Color> colors) {
    const tiers = 8;
    final half = h * .23;
    for (var i = 0; i < tiers; i++) {
      final base = -h * (.10 + .78 * i / tiers);
      final w = half * (1 - .82 * i / tiers);
      final tip = base - h * .20;
      final s = sway * (i + 1) / tiers;
      Offset at(double x, double y) => foot + Offset(x + s, y);

      void fill(List<Offset> points, Color color) => canvas.drawPath(
          Path()..addPolygon(points, true), Paint()..color = color);

      fill([
        at(-w, base + h * .035),
        at(-w * .55, base - h * .010),
        at(-w * .40, base + h * .022),
        at(0, base - h * .012),
        at(w * .40, base + h * .022),
        at(w * .55, base - h * .010),
        at(w, base + h * .035),
        at(0, tip),
      ], colors[11]);
      fill([
        at(-w, base + h * .035),
        at(-w * .55, base - h * .010),
        at(-w * .40, base + h * .022),
        at(-w * .08, base - h * .012),
        at(0, tip),
      ], colors[12]);
    }
  }

  void _tent(Canvas canvas, Offset foot, double k, double time) {
    final flicker =
        .5 + .25 * math.sin(time * 7.3) + .25 * math.sin(time * 11.9 + 1);
    canvas.save();
    canvas.translate(foot.dx, foot.dy);
    canvas.scale(k);
    canvas.drawOval(const Rect.fromLTRB(-66, -6, 58, 7),
        _soft(const Color(0x6E000814), 2));
    for (final (color, xy) in _tentShapes) {
      // Higher points ripple slightly, like canvas in a breeze.
      canvas.drawPath(
        _shape(
            xy,
                (x, y) =>
                Offset(x + math.sin(time * 1.8) * .9 * (-y / 66), y)),
        Paint()..color = color,
      );
    }
    if (night) {
      // Firelight inside the doorway.
      canvas.drawPath(
        Path()
          ..moveTo(16, -52)
          ..lineTo(36, 0)
          ..lineTo(2, 0)
          ..close(),
        Paint()
          ..color = const Color(0xFFFF9A3C)
              .withValues(alpha: .20 + .22 * flicker),
      );
    }
    canvas.restore();
  }

  void _campfire(Canvas canvas, Offset at, double time) {
    final flicker = .5 +
        .25 * math.sin(time * 8.1) +
        .15 * math.sin(time * 13.7 + 2) +
        .10 * math.sin(time * 23.3 + 4);

    if (night) {
      // Warm light spilling across the ground.
      canvas.save();
      canvas.translate(at.dx, at.dy);
      canvas.scale(1, .34);
      _glow(canvas, Offset.zero, 62 + 9 * flicker,
          Color.fromRGBO(255, 150, 60, .42 + .18 * flicker));
      canvas.restore();
      _glow(canvas, at.translate(0, -16), 40 + 6 * flicker,
          Color.fromRGBO(255, 140, 50, .30 + .15 * flicker));
    }

    _smoke(canvas, at, time);

    // Crossed logs.
    for (final side in [-1.0, 1.0]) {
      canvas.drawLine(
        at + Offset(-15 * side, 1),
        at + Offset(13 * side, -7),
        Paint()
          ..strokeWidth = 6
          ..strokeCap = StrokeCap.round
          ..color = side < 0
              ? const Color(0xFF4A2D20)
              : const Color(0xFF65402B),
      );
    }

    if (night) {
      _flame(canvas, at.translate(-6, -4), 9, 20, time, 2.0,
          const [Color(0xFFD9461E), Color(0x00FF7A1F)]);
      _flame(canvas, at.translate(6, -4), 8, 18, time, 4.1,
          const [Color(0xFFD9461E), Color(0x00FF7A1F)]);
      _flame(canvas, at.translate(0, -3), 15, 36, time, 0,
          const [Color(0xFFFF6A1A), Color(0xCCFF9A2E)]);
      _flame(canvas, at.translate(1, -3), 10, 24, time, 1.3,
          const [Color(0xFFFFA22B), Color(0xFFFFC94D)]);
      _flame(canvas, at.translate(0, -3), 5, 13, time, 3.2,
          const [Color(0xFFFFF6D0), Color(0xFFFFDC6E)]);

      // Sparks that wander upwards and die out.
      for (var i = 0; i < 9; i++) {
        final p = (time * (.45 + (i % 3) * .12) + i * .137) % 1;
        final x = math.sin(p * 7 + i * 2.1) * (3 + 11 * p) + 9 * p * p;
        canvas.drawCircle(
          at + Offset(x, -12 - 62 * p),
          1.5 * (1 - p * .6),
          Paint()
            ..color = Color.fromRGBO(255, 185, 90, (1 - p) * (1 - p)),
        );
      }
    }

    // Ring of stones in front of the fire.
    for (var i = 0; i < 6; i++) {
      final dx = -18.0 + i * 7.2;
      canvas.drawOval(
        Rect.fromCenter(
            center: at + Offset(dx, 3 + math.sin(i / 5 * math.pi) * 2),
            width: 8,
            height: 5.5),
        Paint()
          ..color = i.isEven
              ? const Color(0xFF7B8EA3)
              : const Color(0xFF60748A),
      );
    }
  }

  /// One tongue of fire that bends and stretches unevenly.
  void _flame(Canvas canvas, Offset base, double half, double height,
      double time, double seed, List<Color> colors) {
    final h = height *
        (1 +
            .13 * math.sin(time * 9.2 + seed) +
            .09 * math.sin(time * 15.1 + seed * 2));
    final sway = half *
        (.35 * math.sin(time * 5.3 + seed) +
            .20 * math.sin(time * 11.4 + seed * 3));
    final tip = base + Offset(sway, -h);
    final path = Path()
      ..moveTo(base.dx, base.dy + 2)
      ..cubicTo(base.dx - half * 1.3, base.dy, base.dx - half * .8,
          base.dy - h * .50, tip.dx, tip.dy)
      ..cubicTo(base.dx + half * .5 + sway, base.dy - h * .55,
          base.dx + half * 1.4, base.dy - h * .12, base.dx, base.dy + 2)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, .9)
        ..shader = LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: colors,
        ).createShader(path.getBounds()),
    );
  }

  /// Smoke swells, thins and leans with the wind as it climbs.
  void _smoke(Canvas canvas, Offset at, double time) {
    const puffs = 14;
    final strength = night ? .16 : .48;
    final rise = night ? 120.0 : 105.0;
    final start = night ? 34.0 : 8.0;
    for (var i = 0; i < puffs; i++) {
      final p = (time / 5.5 + i / puffs) % 1;
      final wind = 26 * p * p + math.sin(time * .9 + p * 6 + i) * 7 * p;
      final fade = math.min(1.0, p * 6) * (1 - p);
      canvas.drawCircle(
        at + Offset(wind, -start - rise * p),
        3 + 12 * p,
        _soft(Color.fromRGBO(228, 234, 242, strength * fade), 3 + 5 * p),
      );
    }
  }

  @override
  bool shouldRepaint(SkyPainter old) =>
      old.part != part || old.ground != ground;
}

/// The box for writing a new task, with its date and time.
class TaskComposer extends StatefulWidget {
  const TaskComposer({super.key, required this.store});

  final TaskStore store;

  @override
  State<TaskComposer> createState() => _TaskComposerState();
}

class _TaskComposerState extends State<TaskComposer>
    with AutomaticKeepAliveClientMixin {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  DateTime? _date;
  TimeOfDay? _time;
  // Keeps half-typed text if the box is scrolled out of view.
  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _add() {
    if (_controller.text.trim().isEmpty) return;
    final day = _date ?? daysAgo(0);
    final minutes = _time == null ? null : _time!.hour * 60 + _time!.minute;
    final now = DateTime.now();
    if (minutes != null &&
        dayKey(day) == dayKey(now) &&
        minutes <= now.hour * 60 + now.minute) {
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(const SnackBar(
          content: Text('That time has already passed. Pick a later one.'),
          behavior: SnackBarBehavior.floating,
        ));
      return;
    }
    widget.store.add(_controller.text, day, minutes);
    _controller.clear();
    setState(() {
      _date = null;
      _time = null;
    });
    _focus.requestFocus(); // keep the keyboard open for the next task
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Rise(
      order: 1,
      child: Box(
        color: kClay,
        radius: 22,
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('What needs doing?',
                style:
                TextStyle(fontSize: 18, fontWeight: FontWeight.w500)),
            const SizedBox(height: 14),
            Row(children: [Expanded(child: TextField(
              controller: _controller,
              focusNode: _focus,
              textInputAction: TextInputAction.done,
              textCapitalization: TextCapitalization.sentences,
              onEditingComplete: () {}, // stops Enter closing the keyboard
              onSubmitted: (_) => _add(),
              style: const TextStyle(
                  color: kCream,
                  fontSize: 19,
                  fontWeight: FontWeight.w500),
              decoration: InputDecoration(
                hintText: 'Write a task...',
                hintStyle: TextStyle(color: cream(0.85)),
                filled: true,
                fillColor: cream(0.12),
                contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14, vertical: 13),
                enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide(color: cream(0.4))),
                focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: const BorderSide(color: kCream)),
                isDense: true,
              ),
            )),
              const SizedBox(width: 10),
              GlassButton(
                icon: Icons.add,
                label: 'Add task',
                tooltip: 'Add task',
                onTap: _add,
              ),
            ]),
            const SizedBox(height: 12),
            DueButtons(
              date: _date,
              time: _time,
              onDate: (d) => setState(() => _date = d),
              onTime: (t) => setState(() => _time = t),
            ),
            if (_date == null && _time == null) ...[
              const SizedBox(height: 10),
              const Text('No date or time: due by the end of today.',
                  style: TextStyle(
                      color: kCream,
                      fontSize: 13,
                      fontWeight: FontWeight.w400)),
            ],
          ],
        ),
      ),
    );
  }
}

class NightPage extends StatelessWidget {
  const NightPage({super.key, required this.store});
  final TaskStore store;
  @override
  Widget build(BuildContext context) {
    final tasks = store.tasks.where((t) => !t.done).toList();
    final now = DateTime.now();
    final part = dayPartNow();
    return Container(
      decoration: const BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter,
          colors: [Color(0xFF102C4C), Color(0xFF071A31)])),
      child: ListView(padding: pagePadding(context), children: [
        LandscapeHero(part: part, title: part.greeting, subtitle: part.subtitle,
            percent: (store.scoreOn(now) ?? 0).round(), streak: store.streak,
            date: '${now.day} ${kMonthNames[now.month-1]} ${now.year}'),
        const SizedBox(height: 16),
        TaskComposer(store: store),
        const SizedBox(height: 22),
        Row(children: [Expanded(child: Text('YOUR TASKS', style: heading(25))),
          Text('${tasks.length} LEFT', style: TextStyle(color: Colors.white.withValues(alpha:.72), fontSize:11, letterSpacing:1))]),
        const SizedBox(height: 12),
        if (tasks.isEmpty) Box(color: const Color(0xFF183B5D), padding: const EdgeInsets.all(20),
            child: Text(part.allDone, style: const TextStyle(color: Colors.white))),
        for (final task in tasks) Padding(padding: const EdgeInsets.only(bottom:10), child: Box(
            color: const Color(0xFF173858), radius:20, padding: const EdgeInsets.all(15),
            child: Row(children: [IconButton(onPressed:()=>store.toggle(task.id), icon: const Icon(Icons.circle_outlined, color: Colors.white)),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children:[
                Text(task.title, style: const TextStyle(color:Colors.white, fontSize:15, fontWeight:FontWeight.w600)),
                const SizedBox(height:3), Text(dueText(context,task), style: TextStyle(color:Colors.white.withValues(alpha:.65),fontSize:11)),
              ])), const Icon(Icons.chevron_right, color:Colors.white54)]))),
      ]),
    );
  }
}

// ───────────────────────── Due date and time ─────────────────────────

Future<DateTime?> pickDate(BuildContext context, DateTime? current) {
  final today = daysAgo(0);
  final initial = current ?? today;
  return showDatePicker(
    context: context,
    initialDate: initial,
    firstDate: initial.isBefore(today) ? initial : today,
    lastDate: DateTime(today.year + 10, 12, 31),
    barrierColor: kBrown.withValues(alpha: 0.55),
  );
}

Future<TimeOfDay?> pickTime(BuildContext context, TimeOfDay? current) =>
    showTimePicker(
      context: context,
      initialTime: current ?? TimeOfDay.now(),
      barrierColor: kBrown.withValues(alpha: 0.55),
    );

/// The date and time buttons, used when adding and editing.
class DueButtons extends StatelessWidget {
  const DueButtons({
    super.key,
    required this.date,
    required this.time,
    required this.onDate,
    required this.onTime,
  });

  final DateTime? date;
  final TimeOfDay? time;
  final ValueChanged<DateTime?> onDate;
  final ValueChanged<TimeOfDay?> onTime;

  @override
  Widget build(BuildContext context) {
    final words = MaterialLocalizations.of(context);
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        GlassButton(
          icon: Icons.event,
          label: date == null ? 'Date' : words.formatShortMonthDay(date!),
          tooltip: 'Choose due date',
          onTap: () async {
            final picked = await pickDate(context, date);
            if (picked != null && context.mounted) onDate(picked);
          },
        ),
        GlassButton(
          icon: Icons.schedule,
          label: time == null ? 'Time' : words.formatTimeOfDay(time!),
          tooltip: 'Choose due time',
          onTap: () async {
            final picked = await pickTime(context, time);
            if (picked != null && context.mounted) onTime(picked);
          },
        ),
        if (date != null || time != null)
          GlassButton(
            icon: Icons.close,
            tooltip: 'Clear date and time',
            onTap: () {
              onDate(null);
              onTime(null);
            },
          ),
      ],
    );
  }
}

const kMotivationalPhrases = [
  'One Step',
  'Let’s Start',
  'Keep Going',
  'Stay Focused',
  'Dream Big',
  'Move Forward',
  'Begin Now',
  'Make Progress',
  'Choose Growth',
  'Stay Strong',
  'Rise Higher',
  'Think Positive',
  'Work Smart',
  'Build Habits',
  'Trust Yourself',
  'Keep Learning',
  'Be Consistent',
  'Start Small',
  'Aim Higher',
  'Stay Curious',
  'Push Forward',
  'Create Today',
  'Find Balance',
  'Take Action',
  'Own Today',
  'Grow Daily',
  'Stay Ready',
  'Be Brave',
  'Keep Building',
  'Make It Happen',
  'Never Settle',
  'Focus Forward',
  'Shine Bright',
  'Stay Driven',
  'Do Better',
  'Believe More',
  'Enjoy Growth',
  'Make Waves',
  'Be Present',
  'Move With Purpose',
  'Chase Goals',
  'Think Bigger',
  'Stay Patient',
  'Keep Creating',
  'Take Charge',
  'Live Fully',
  'Stay Humble',
  'Rise Again',
  'Progress Matters',
  'You Can',
];

// ───────────────────────── Today ─────────────────────────
class TodayPage extends StatefulWidget {
  const TodayPage({super.key, required this.store});

  final TaskStore store;

  @override
  State<TodayPage> createState() => _TodayPageState();
}

class _TodayPageState extends State<TodayPage> {
  String _motivation = 'ONE STEP';

  @override
  void initState() {
    super.initState();
    _chooseMotivation();
  }

  Future<void> _chooseMotivation() async {
    final prefs = await SharedPreferences.getInstance();
    final previous = prefs.getInt('last_motivation_index') ?? -1;
    final random = math.Random();
    var next = random.nextInt(kMotivationalPhrases.length);
    if (kMotivationalPhrases.length > 1 && next == previous) {
      next = (next + 1 + random.nextInt(kMotivationalPhrases.length - 1)) %
          kMotivationalPhrases.length;
    }
    await prefs.setInt('last_motivation_index', next);
    if (mounted) setState(() => _motivation = kMotivationalPhrases[next].toUpperCase());
  }

  bool _cards = true;
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _delete(Task task) {
    final store = widget.store;
    final messenger = ScaffoldMessenger.of(context);
    store.delete(task.id);
    messenger
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 4),
        content: Row(
          children: [
            const Expanded(child: Text('Task deleted')),
            GlassButton(
              label: 'Undo',
              tooltip: 'Undo delete',
              onTap: () {
                store.restore(task.id);
                messenger.hideCurrentSnackBar();
              },
            ),
          ],
        ),
      ));
  }

  void _edit(Task task) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => EditSheet(store: widget.store, task: task),
    );
  }

  void _openTrash() {
    showModalBottomSheet<void>(
      context: context,
      builder: (_) => TrashSheet(store: widget.store),
    );
  }

  Widget _tile(Task task) => Padding(
    key: ValueKey(task.id),
    padding: const EdgeInsets.only(bottom: 10),
    child: Dismissible(
      key: ValueKey('swipe-${task.id}'),
      direction: DismissDirection.endToStart,
      onDismissed: (_) => _delete(task),
      background: const Box(
        color: kClay,
        child: Align(
          alignment: Alignment.centerRight,
          child: Icon(Icons.delete_outline, color: kCream),
        ),
      ),
      child: TaskTile(
        task: task,
        onToggle: () => widget.store.toggle(task.id),
        onEdit: () => _edit(task),
        onDuplicate: () => widget.store.duplicate(task.id),
        onDelete: () => _delete(task),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final key = dayKey(DateTime.now());
    final all = store.tasks;
    final today = all.where((t) => t.day == key).toList();
    final overdue =
    all.where((t) => !t.done && t.day.compareTo(key) < 0).toList();
    final upcoming = all.where((t) => t.day.compareTo(key) > 0).toList();
    final done = today.where((t) => t.done).length;
    final percent = store.scoreOn(DateTime.now()) ?? 0;
    final now = DateTime.now();
    final queue = [...overdue, ...today, ...upcoming];

    final screenHeight = MediaQuery.sizeOf(context).height;
    final heroHeight = screenHeight * 0.88;
    final scroll = _scrollController.hasClients ? _scrollController.offset : 0.0;
    final blur = (scroll / 150).clamp(0.0, 1.0) * 11.0;
    final heroFade = (1.0 - scroll / (heroHeight * 0.72)).clamp(0.0, 1.0);

    return Stack(
      fit: StackFit.expand,
      children: [
        // The animated sky stays behind the whole page.
        AnimatedBuilder(
          animation: _scrollController,
          builder: (context, _) => ImageFiltered(
            imageFilter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur),
            child: SkyScene(part: dayPartNow()),
          ),
        ),
        // A restrained dark overlay keeps overlaid text legible.
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0x1A000814), Color(0x00000000), Color(0xA60D243C)],
              stops: [0, .68, 1],
            ),
          ),
        ),
        // All hero copy is drawn directly over the landscape.
        Positioned(
          left: 25, right: 25, top: MediaQuery.paddingOf(context).top + 34,
          child: IgnorePointer(
            child: Opacity(
              opacity: heroFade,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${DateTime.now().day} ${kMonthNames[DateTime.now().month - 1]} ${DateTime.now().year}'.toUpperCase(),
                      style: const TextStyle(color: Color(0xFFD7EAF0), fontSize: 10, letterSpacing: 1.3)),
                  const SizedBox(height: 14),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 650),
                    transitionBuilder: (child, animation) => FadeTransition(
                      opacity: animation,
                      child: SlideTransition(position: Tween<Offset>(begin: const Offset(0, .12), end: Offset.zero).animate(animation), child: child),
                    ),
                    child: Text(_motivation, key: ValueKey(_motivation), style: heading(39, const Color(0xFFF3F1E8))),
                  ),
                  const SizedBox(height: 7),
                  Text('${dayPartNow().greeting} · ${dayPartNow().subtitle}', style: const TextStyle(color: Colors.white, fontSize: 12, shadows: [Shadow(color: Color(0xAA071A31), blurRadius: 8)])),
                ],
              ),
            ),
          ),
        ),
        Positioned(
          left: 25,
          right: 25,
          bottom: screenHeight * (1 - kCampGround) - 22,
          child: IgnorePointer(
            child: Opacity(
              opacity: heroFade,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('${percent.round()}%', style: heading(43)),
                      const Text('DAILY COMPLETED',
                          style: TextStyle(
                              color: Color(0xFFE2EEF1),
                              fontSize: 10,
                              letterSpacing: 1.1)),
                    ],
                  ),
                  const Spacer(),
                  const Icon(Icons.local_fire_department_rounded,
                      color: kOrange, size: 24),
                  Text('${store.streak}', style: heading(23)),
                ],
              ),
            ),
          ),
        ),
        NotificationListener<ScrollNotification>(
          onNotification: (_) { setState(() {}); return false; },
          child: ListView(
            controller: _scrollController,
            padding: EdgeInsets.only(
                top: heroHeight - 12,
                left: 16,
                right: 16,
                bottom: MediaQuery.paddingOf(context).bottom + 28),
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(30),
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(17, 20, 17, 18),
                    decoration: BoxDecoration(
                      color: const Color(0x991C4774),
                      borderRadius: BorderRadius.circular(30),
                      border: Border.all(color: const Color(0x669AD0E2), width: 1),
                      boxShadow: const [BoxShadow(color: Color(0x55000000), blurRadius: 28, offset: Offset(0, 12))],
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (queue.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text(
                                'No tasks yet. Add one in the ${dayPartNow().label} tab.',
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: kCream)),
                          ),
                        if (queue.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Align(
                            alignment: Alignment.centerRight,
                            child: FilledButton.icon(
                              style: FilledButton.styleFrom(backgroundColor: kBrown),
                              icon: Icon(_cards ? Icons.view_list : Icons.style),
                              label: Text(_cards ? 'List view' : 'Card view'),
                              onPressed: () => setState(() => _cards = !_cards),
                            ),
                          ),
                        ],
                        if (_cards && queue.isNotEmpty)
                          TaskDeck(
                            tasks: queue,
                            onToggle: (t) => widget.store.toggle(t.id),
                            onEdit: _edit,
                            onDuplicate: (t) => widget.store.duplicate(t.id),
                            onDelete: _delete,
                          )
                        else ...[
                          if (overdue.isNotEmpty) ...[
                            const SectionTitle('Overdue'),
                            for (final t in overdue) _tile(t),
                          ],
                          if (today.isNotEmpty) ...[
                            const SectionTitle('Today'),
                            for (final t in today) _tile(t),
                          ],
                          if (upcoming.isNotEmpty) ...[
                            const SectionTitle('Upcoming'),
                            for (final t in upcoming) _tile(t),
                          ],
                        ],
                        const SizedBox(height: 16),
                        Box(
                          color: kBrown,
                          padding: const EdgeInsets.all(12),
                          child: Wrap(
                            alignment: WrapAlignment.center,
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              GlassButton(
                                icon: Icons.undo,
                                label: 'Undo',
                                tooltip: 'Undo last action',
                                onTap: store.canUndo ? store.undo : null,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// One task at a time, stacked like cards. Swipe left or right to move.
class TaskDeck extends StatefulWidget {
  const TaskDeck({
    super.key,
    required this.tasks,
    required this.onToggle,
    required this.onEdit,
    required this.onDuplicate,
    required this.onDelete,
  });

  final List<Task> tasks;
  final ValueChanged<Task> onToggle, onEdit, onDuplicate, onDelete;

  @override
  State<TaskDeck> createState() => _TaskDeckState();
}

class _TaskDeckState extends State<TaskDeck> {
  int _index = 0;
  int _direction = 1;

  void _move(int step) => setState(() {
    _direction = step;
    _index = (_index + step) % widget.tasks.length;
  });

  @override
  Widget build(BuildContext context) {
    final count = widget.tasks.length;
    final i = math.min(_index, count - 1);
    _index = i;
    final task = widget.tasks[i];

    Widget behind(double inset, Color color) => Positioned(
      top: inset,
      bottom: inset,
      right: 28 - inset * 2,
      width: 80,
      child: DecoratedBox(
        decoration: BoxDecoration(
            color: color, borderRadius: BorderRadius.circular(30)),
      ),
    );

    Widget action(IconData icon, String tip, ValueChanged<Task> run) =>
        GlassButton(icon: icon, tooltip: tip, onTap: () => run(task));

    final card = SizedBox(
      key: ValueKey(task.id),
      width: double.infinity,
      height: 320,
      child: Box(
        color: task.done ? kClay : kBrown,
        radius: 30,
        padding: const EdgeInsets.all(22),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(dueText(context, task),
                style: TextStyle(
                    color: task.overdue ? kOrange : kCream,
                    fontWeight: FontWeight.w500)),
            const SizedBox(height: 16),
            Expanded(
              child: Text(task.title.toUpperCase(),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: heading(48).copyWith(
                      decoration:
                      task.done ? TextDecoration.lineThrough : null,
                      decorationColor: kCream)),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                action(task.done ? Icons.check : Icons.circle_outlined,
                    task.done ? 'Mark as not done' : 'Mark as completed',
                    widget.onToggle),
                action(Icons.edit_outlined, 'Edit', widget.onEdit),
                action(Icons.copy_outlined, 'Duplicate', widget.onDuplicate),
                action(Icons.delete_outline, 'Delete', widget.onDelete),
              ],
            ),
          ],
        ),
      ),
    );

    return Column(
      children: [
        const SizedBox(height: 8),
        GestureDetector(
          onHorizontalDragEnd: (d) {
            final v = d.primaryVelocity ?? 0;
            if (count > 1 && v != 0) _move(v < 0 ? 1 : -1);
          },
          child: Stack(
            children: [
              if (count > 2) behind(32, kPeach),
              if (count > 1) behind(16, const Color(0xFF5B8DBE)),
              Padding(
                padding: const EdgeInsets.only(right: 28),
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 300),
                  transitionBuilder: (child, a) => SlideTransition(
                    position: Tween(
                        begin: Offset(
                            child.key == ValueKey(task.id)
                                ? 0.3 * _direction
                                : -0.3 * _direction,
                            0),
                        end: Offset.zero)
                        .animate(a),
                    child: FadeTransition(opacity: a, child: child),
                  ),
                  child: card,
                ),
              ),
            ],
          ),
        ),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            IconButton(
                color: kCream,
                tooltip: 'Previous task',
                onPressed: count > 1 ? () => _move(-1) : null,
                icon: const Icon(Icons.chevron_left)),
            Text('${i + 1} of $count', style: const TextStyle(color: kCream)),
            IconButton(
                color: kCream,
                tooltip: 'Next task',
                onPressed: count > 1 ? () => _move(1) : null,
                icon: const Icon(Icons.chevron_right)),
          ],
        ),
      ],
    );
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(6, 18, 6, 10),
    child: Text(text.toUpperCase(), style: heading(28)),
  );
}

String dueText(BuildContext context, Task task) {
  final words = MaterialLocalizations.of(context);
  final time = task.minutes == null
      ? null
      : words.formatTimeOfDay(
      TimeOfDay(hour: task.minutes! ~/ 60, minute: task.minutes! % 60));
  final isToday = task.day == dayKey(DateTime.now());
  final day = isToday ? 'Today' : words.formatShortMonthDay(task.due);
  final when = time == null ? day : '$day, $time';

  if (task.done) return 'Completed · $when';
  if (task.overdue) return 'Overdue · $when';
  if (!isToday) return when;
  final left = task.due.difference(DateTime.now());
  return '$when · ${left.inHours}h ${left.inMinutes % 60}m left';
}

class TaskTile extends StatelessWidget {
  const TaskTile({
    super.key,
    required this.task,
    required this.onToggle,
    required this.onEdit,
    required this.onDuplicate,
    required this.onDelete,
  });

  final Task task;
  final VoidCallback onToggle;
  final VoidCallback onEdit;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    return Box(
      color: task.done
          ? kClay
          : kBrown,
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
      child: Column(
        children: [
          Row(
            children: [
              GlassButton(
                icon: task.done ? Icons.check : Icons.circle_outlined,
                tooltip: task.done ? 'Mark as not done' : 'Mark as completed',
                onTap: onToggle,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(task.title.toUpperCase(),
                        style: heading(24).copyWith(
                          decoration: task.done
                              ? TextDecoration.lineThrough
                              : TextDecoration.none,
                          decorationColor: kCream,
                        )),
                    const SizedBox(height: 2),
                    Text(dueText(context, task),
                        style: TextStyle(
                            color: task.overdue ? kOrange : kCream,
                            fontSize: 13,
                            fontWeight: FontWeight.w400)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              GlassButton(
                  icon: Icons.edit_outlined,
                  tooltip: 'Edit',
                  onTap: onEdit),
              const SizedBox(width: 8),
              GlassButton(
                  icon: Icons.copy_outlined,
                  tooltip: 'Duplicate',
                  onTap: onDuplicate),
              const SizedBox(width: 8),
              GlassButton(
                  icon: Icons.delete_outline,
                  tooltip: 'Delete',
                  onTap: onDelete),
            ],
          ),
        ],
      ),
    );
  }
}

class EditSheet extends StatefulWidget {
  const EditSheet({super.key, required this.store, required this.task});

  final TaskStore store;
  final Task task;

  @override
  State<EditSheet> createState() => _EditSheetState();
}

class _EditSheetState extends State<EditSheet> {
  late final _controller = TextEditingController(text: widget.task.title);
  late DateTime? _date = DateTime.parse(widget.task.day);
  late TimeOfDay? _time = widget.task.minutes == null
      ? null
      : TimeOfDay(
      hour: widget.task.minutes! ~/ 60, minute: widget.task.minutes! % 60);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    if (_controller.text.trim().isEmpty) return;
    widget.store.update(
      widget.task.id,
      _controller.text,
      _date ?? daysAgo(0),
      _time == null ? null : _time!.hour * 60 + _time!.minute,
    );
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
          22, 22, 22, MediaQuery.viewInsetsOf(context).bottom + 22),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('EDIT TASK', style: heading(26)),
          const SizedBox(height: 14),
          Box(
            color: kClay,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: TextField(
              controller: _controller,
              autofocus: true,
              onSubmitted: (_) => _save(),
              decoration: const InputDecoration(border: InputBorder.none),
            ),
          ),
          const SizedBox(height: 14),
          DueButtons(
            date: _date,
            time: _time,
            onDate: (d) => setState(() => _date = d),
            onTime: (t) => setState(() => _time = t),
          ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerRight,
            child: GlassButton(
                icon: Icons.check,
                label: 'Save',
                tooltip: 'Save changes',
                onTap: _save),
          ),
        ],
      ),
    );
  }
}

class TrashSheet extends StatelessWidget {
  const TrashSheet({super.key, required this.store});

  final TaskStore store;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.all(22),
        children: [
          Text('DELETED TASKS', style: heading(26)),
          const SizedBox(height: 14),
          if (store.trash.isEmpty) const Text('Nothing here.'),
          for (final t in store.trash)
            Padding(
              key: ValueKey(t.id),
              padding: const EdgeInsets.only(bottom: 8),
              child: Box(
                color: kClay,
                padding: const EdgeInsets.fromLTRB(16, 10, 10, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(t.title,
                          style: const TextStyle(
                              fontWeight: FontWeight.w500)),
                    ),
                    GlassButton(
                      icon: Icons.restore,
                      label: 'Restore',
                      tooltip: 'Restore task',
                      onTap: () => store.restore(t.id),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ───────────────────────── Progress ─────────────────────────
class ProgressPage extends StatefulWidget {
  const ProgressPage({super.key, required this.store});

  final TaskStore store;

  @override
  State<ProgressPage> createState() => _ProgressPageState();
}

class _ProgressPageState extends State<ProgressPage> {
  int _range = 7;

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final dates = [for (var i = _range - 1; i >= 0; i--) daysAgo(i)];
    final scores = [for (final d in dates) store.scoreOn(d)];
    // Average of the 7 days ending on each date.
    final trend = [
      for (var i = _range - 1; i >= 0; i--)
        meanOf([for (var j = 0; j < 7; j++) store.scoreOn(daysAgo(i + j))])
    ];

    return ListView(
      padding: pagePadding(context),
      children: [
        Text('Hello, Ridhan', style: heading(30)),
        const SizedBox(height: 6),
        Text(
          'Small steps add up. Keep your momentum going.',
          style: TextStyle(color: kMutedInk, fontSize: 13, height: 1.45, fontWeight: FontWeight.w500),
        ),
        const SizedBox(height: 18),
        Rise(child: StreakCard(streak: store.streak)),
        const SizedBox(height: 12),
        Rise(
          order: 1,
          child: Box(
            color: kBrown,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text('PERFORMANCE', style: heading(24)),
                    ),
                    SizedBox(
                      width: 110,
                      child: LiquidSwitch(
                        labels: const ['7D', '30D'],
                        index: _range == 7 ? 0 : 1,
                        onChanged: (i) =>
                            setState(() => _range = i == 0 ? 7 : 30),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                WaveChart(
                  key: ValueKey(_range), // redraws when the range changes
                  dates: dates,
                  scores: scores,
                  trend: trend,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        Rise(order: 2, child: DayReport(store: store)),
        const SizedBox(height: 12),
        Rise(order: 3, child: MonthCalendar(store: store)),
      ],
    );
  }
}

// ───────────────────────── Streak flame ─────────────────────────

/// A living flame for the streak. Tap it to make it flare up.
class StreakCard extends StatefulWidget {
  const StreakCard({super.key, required this.streak});

  final int streak;

  @override
  State<StreakCard> createState() => _StreakCardState();
}

class _StreakCardState extends State<StreakCard> with TickerProviderStateMixin {
  late final _burn = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1800))
    ..repeat();
  late final _flare = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 900));

  @override
  void dispose() {
    _burn.dispose();
    _flare.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final streak = widget.streak;
    return Semantics(
      button: true,
      label: '$streak day streak',
      child: GestureDetector(
        onTap: () => _flare.forward(from: 0),
        child: Box(
          color: kBrown,
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
          child: Row(
            children: [
              RepaintBoundary(
                child: CustomPaint(
                  size: const Size(104, 130),
                  painter: FlamePainter(_burn, _flare, streak == 0 ? 0.72 : 1),
                ),
              ),
              const SizedBox(width: 20),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('$streak', style: heading(64)),
                    Text('DAY STREAK', style: heading(22, kPeach)),
                    const SizedBox(height: 4),
                    Text(
                      streak == 0
                          ? 'Finish every task today to light it up.'
                          : 'Keep the fire going.',
                      style: const TextStyle(fontSize: 14),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class FlamePainter extends CustomPainter {
  FlamePainter(this.burn, this.flare, this.strength)
      : super(repaint: Listenable.merge([burn, flare]));

  final Animation<double> burn;
  final Animation<double> flare;
  final double strength;

  @override
  void paint(Canvas canvas, Size size) {
    final a = burn.value * math.pi * 2;
    final boost = math.sin(flare.value * math.pi); // rises, then settles
    final cx = size.width / 2;
    final base = size.height - 8;

    final glowCenter = Offset(cx, base - size.height * 0.30);
    final glowRadius =
        size.width * (0.56 + 0.04 * math.sin(a * 2) + 0.12 * boost);
    canvas.drawCircle(
      glowCenter,
      glowRadius,
      Paint()
        ..shader = RadialGradient(colors: [
          kOrange.withValues(alpha: 0.55),
          kOrange.withValues(alpha: 0),
        ]).createShader(
            Rect.fromCircle(center: glowCenter, radius: glowRadius)),
    );

    // Three tongues of flame, each flickering at its own pace.
    void tongue(double scale, double phase, List<Color> colors) {
      final w = size.width * 0.82 * scale * strength;
      final h = size.height *
          0.86 *
          scale *
          strength *
          (1 + 0.06 * math.sin(a * 3 + phase) + 0.12 * boost);
      final sway = math.sin(a * 2 + phase) * w * 0.12;
      final lick = math.sin(a * 3 + phase * 1.7) * w * 0.06;

      final path = Path()
        ..moveTo(cx, base)
        ..cubicTo(cx - w * 0.55, base, cx - w * 0.58, base - h * 0.36,
            cx - w * 0.30 + lick, base - h * 0.64)
        ..quadraticBezierTo(
            cx - w * 0.24, base - h * 0.46, cx - w * 0.12, base - h * 0.46)
        ..cubicTo(cx - w * 0.22, base - h * 0.70, cx + sway * 0.2,
            base - h * 0.80, cx + sway, base - h)
        ..cubicTo(cx + w * 0.04 + sway * 0.4, base - h * 0.72, cx + w * 0.56,
            base - h * 0.56 + lick, cx + w * 0.48, base - h * 0.28)
        ..cubicTo(
            cx + w * 0.43, base - h * 0.08, cx + w * 0.24, base, cx, base)
        ..close();

      canvas.drawPath(
        path,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.bottomCenter,
            end: Alignment.topCenter,
            colors: colors,
          ).createShader(Rect.fromLTWH(cx - w / 2, base - h, w, h)),
      );
    }

    tongue(1.0, 0, [const Color(0xFFF2711C), kOrange]);
    tongue(0.68, 2.1, [const Color(0xFFFFD36B), kOrange]);
    tongue(0.40, 4.2, [kCream, const Color(0xFFFFD36B)]);

    // Sparks drifting upwards.
    for (var i = 0; i < 7; i++) {
      final p = (burn.value + i / 7) % 1;
      final x = cx + math.sin(p * 5 + i * 2.4) * size.width * 0.30;
      final y = base - size.height * (0.30 + 0.66 * p);
      canvas.drawCircle(Offset(x, y), (2.6 + 1.5 * boost) * (1 - p),
          Paint()..color = kOrange.withValues(alpha: 1 - p));
    }
  }

  @override
  bool shouldRepaint(FlamePainter old) => old.strength != strength;
}

// ───────────────────────── Deadline report ─────────────────────────

String lateText(Duration d) {
  if (d.inDays > 0) return '${d.inDays}d ${d.inHours % 24}h';
  if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes % 60}m';
  if (d.inMinutes > 0) return '${d.inMinutes}m';
  return 'under 1m';
}

/// One ring per task that fills when it is finished in time, followed by
/// a negative chart of the tasks that ran past their deadline.
class DayReport extends StatefulWidget {
  const DayReport({super.key, required this.store});

  final TaskStore store;

  @override
  State<DayReport> createState() => _DayReportState();
}

class _DayReportState extends State<DayReport> {
  static const _maxRings = 6;
  int _back = 0; // days before today

  double _deadlineProgress(Task task) {
    if (task.done) return 1.0;
    final now = DateTime.now().millisecondsSinceEpoch;
    final start = task.createdAt;
    final end = task.due.millisecondsSinceEpoch;
    if (end <= start) return now >= end ? 1.0 : 0.0;
    return ((now - start) / (end - start)).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final day = daysAgo(_back);
    final tasks = widget.store.tasksOn(day);
    final missed = tasks.where((t) => t.isLate).toList()
      ..sort((a, b) => (b.lateness ?? Duration.zero)
          .compareTo(a.lateness ?? Duration.zero));
    final longest = missed.fold<int>(
        1, (m, t) => math.max(m, t.lateness?.inSeconds ?? 0));
    final onTime = tasks.where((t) => t.onTime).length;
    final colors = [kSky, kCream, kSage, kPeach];
    final title = _back == 0
        ? 'Today'
        : MaterialLocalizations.of(context).formatMediumDate(day);

    return Box(
      color: kBrown,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('DEADLINES', style: heading(24)),
          const SizedBox(height: 10),
          Row(
            children: [
              GlassButton(
                icon: Icons.chevron_left,
                tooltip: 'Previous day',
                onTap: () => setState(() => _back++),
              ),
              Expanded(child: Text(title, textAlign: TextAlign.center)),
              GlassButton(
                icon: Icons.chevron_right,
                tooltip: 'Next day',
                onTap: _back > 0 ? () => setState(() => _back--) : null,
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (tasks.isEmpty)
            const Text('No tasks on this day.', textAlign: TextAlign.center)
          else ...[
            Center(
              child: Grow(
                key: ValueKey(_back),
                ms: 1400,
                builder: (t) => CustomPaint(
                  size: const Size.square(190),
                  painter: RingsPainter(
                    [for (final x in tasks.take(_maxRings)) _deadlineProgress(x)],
                    colors,
                    t,
                  ),
                  child: SizedBox.square(
                    dimension: 190,
                    child: Center(
                      child: Text('$onTime/${tasks.length}',
                          style: heading(20)),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 14),
            for (var i = 0; i < tasks.length; i++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 5,
                      backgroundColor: i < _maxRings
                          ? colors[i % colors.length]
                          : cream(0.25),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(tasks[i].title,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      tasks[i].onTime
                          ? 'On time'
                          : tasks[i].isLate
                          ? (tasks[i].done ? 'Late' : 'Missed')
                          : 'Pending',
                      style: const TextStyle(fontSize: 13),
                    ),
                  ],
                ),
              ),
            if (tasks.length > _maxRings)
              Text('Rings show the first $_maxRings tasks.',
                  style: TextStyle(fontSize: 12, color: cream(0.7))),
          ],
          if (missed.isNotEmpty) ...[
            const SizedBox(height: 20),
            Text('PAST DEADLINE', style: heading(20, kPeach)),
            const SizedBox(height: 8),
            for (final t in missed) _lateBar(t, longest),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  longest > 1 ? '−${lateText(Duration(seconds: longest))}' : '',
                  style: TextStyle(fontSize: 12, color: cream(0.7)),
                ),
                Text('Deadline',
                    style: TextStyle(fontSize: 12, color: cream(0.7))),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// Bars grow leftwards from the deadline line, scaled to the latest task.
  Widget _lateBar(Task task, int longest) {
    final lateness = task.lateness;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(task.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
              const SizedBox(width: 8),
              Text(
                lateness == null
                    ? 'time not saved'
                    : '−${lateText(lateness)}'
                    '${task.done ? '' : ' and counting'}',
                style: const TextStyle(fontSize: 13),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Container(
            height: 14,
            alignment: Alignment.centerRight,
            decoration: BoxDecoration(
              border: Border(right: BorderSide(color: kCream, width: 2)),
            ),
            child: Grow(
              builder: (t) => FractionallySizedBox(
                widthFactor: lateness == null
                    ? 0
                    : (lateness.inSeconds / longest).clamp(0.02, 1.0) * t,
                heightFactor: 1,
                child: const DecoratedBox(
                  decoration: BoxDecoration(
                    color: kSky,
                    borderRadius:
                    BorderRadius.horizontal(left: Radius.circular(7)),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Thin concentric rings starting at 12 o'clock, outermost first.
class RingsPainter extends CustomPainter {
  RingsPainter(this.progress, this.colors, this.t);

  final List<double> progress;
  final List<Color> colors;
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    if (progress.isEmpty) return;
    final step = math.min(19.0, (size.width / 2 - 26) / progress.length);
    for (var i = 0; i < progress.length; i++) {
      final rect = Rect.fromCircle(
          center: center, radius: size.width / 2 - 6 - i * step);
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = step * 0.55
        ..strokeCap = StrokeCap.round
        ..color = cream(0.12);
      canvas.drawArc(rect, 0, math.pi * 2, false, paint);
      if (progress[i] > 0) {
        paint.color = colors[i % colors.length];
        canvas.drawArc(rect, -math.pi / 2,
            math.pi * 2 * progress[i].clamp(0.0, 1.0) * t, false, paint);
      }
    }
  }

  @override
  bool shouldRepaint(RingsPainter old) => true;
}

// ───────────────────────── Performance chart ─────────────────────────

/// Two smooth waves: each day's score and the 7-day trend. Tap or drag to read.
class WaveChart extends StatefulWidget {
  const WaveChart(
      {super.key,
        required this.dates,
        required this.scores,
        required this.trend});

  final List<DateTime> dates;
  final List<double?> scores;
  final List<double> trend;

  @override
  State<WaveChart> createState() => _WaveChartState();
}

class _WaveChartState extends State<WaveChart> {
  int? _selected;

  @override
  Widget build(BuildContext context) {
    final last = widget.dates.length - 1;
    final i = math.min(_selected ?? last, last);
    final date = widget.dates[i];
    final score = widget.scores[i];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${date.day}/${date.month}  •  '
              '${score == null ? 'no tasks' : '${score.round()}%'}'
              '  •  trend ${widget.trend[i].round()}%',
          style: TextStyle(color: cream(0.8)),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            const ChartKey('Daily score', kSky),
            const SizedBox(width: 16),
            ChartKey('7-day trend', kSage),
          ],
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, box) {
            void pick(double x) {
              final index = (x / box.maxWidth * last).round().clamp(0, last);
              setState(() => _selected = index);
            }

            return GestureDetector(
              onTapDown: (d) => pick(d.localPosition.dx),
              onHorizontalDragUpdate: (d) => pick(d.localPosition.dx),
              child: Grow(
                ms: 1400,
                builder: (t) => CustomPaint(
                  size: Size(box.maxWidth, 170),
                  painter: WavePainter(widget.scores, widget.trend, i, t),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            for (final d in [
              widget.dates.first,
              widget.dates[widget.dates.length ~/ 2],
              widget.dates.last
            ])
              Text('${d.day}/${d.month}',
                  style: TextStyle(color: cream(0.7), fontSize: 11)),
          ],
        ),
      ],
    );
  }
}

/// A small colour key for the chart.
class ChartKey extends StatelessWidget {
  const ChartKey(this.label, this.color, {super.key});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      CircleAvatar(radius: 5, backgroundColor: color),
      const SizedBox(width: 6),
      Text(label, style: const TextStyle(fontSize: 12)),
    ],
  );
}

class WavePainter extends CustomPainter {
  WavePainter(this.scores, this.trend, this.selected, this.t);

  final List<double?> scores;
  final List<double> trend;
  final int selected;
  final double t;

  @override
  void paint(Canvas canvas, Size size) {
    const pad = 8.0;
    final h = size.height - pad * 2;
    Offset point(int i, double v) => Offset(
        size.width * i / (scores.length - 1), pad + h * (1 - v / 100));

    final grid = Paint()..color = cream(0.15);
    for (final v in [0.0, 50.0, 100.0]) {
      final y = point(0, v).dy;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }

    void wave(List<double> values, Color color) {
      var p = point(0, values.first);
      final line = Path()..moveTo(p.dx, p.dy);
      for (var i = 1; i < values.length; i++) {
        final next = point(i, values[i]);
        final mid = (p.dx + next.dx) / 2;
        line.cubicTo(mid, p.dy, mid, next.dy, next.dx, next.dy);
        p = next;
      }
      final area = Path.from(line)
        ..lineTo(size.width, size.height - pad)
        ..lineTo(0, size.height - pad)
        ..close();
      canvas.drawPath(
        area,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              color.withValues(alpha: 0.45),
              color.withValues(alpha: 0.02),
            ],
          ).createShader(Offset.zero & size),
      );
      canvas.drawPath(
        line,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3
          ..strokeCap = StrokeCap.round
          ..color = color,
      );
    }

    // Sweep the chart in from the left.
    canvas.save();
    canvas.clipRect(Rect.fromLTWH(-8, 0, (size.width + 16) * t, size.height));
    wave(trend, kSage);
    wave([for (final s in scores) s ?? 0], kSky);

    for (var i = 0; i < scores.length; i++) {
      if (scores[i] == null || (scores.length > 7 && i != selected)) continue;
      final c = point(i, scores[i]!);
      canvas.drawCircle(c, i == selected ? 7 : 5, Paint()..color = kCream);
      canvas.drawCircle(c, i == selected ? 4 : 3, Paint()..color = kSky);
    }
    canvas.restore();

    final x = point(selected, 0).dx;
    canvas.drawLine(Offset(x, pad), Offset(x, size.height - pad),
        Paint()..color = cream(0.35));
  }

  @override
  bool shouldRepaint(WavePainter old) => true;
}

// ───────────────────────── Calendar ─────────────────────────

/// Darker to brighter as more tasks are completed, like GitHub in dark mode.
final kHeat = <Color>[
  cream(0.10),
  Color.lerp(kGreen, kCream, 0.28)!,
  Color.lerp(kGreen, kCream, 0.50)!,
  Color.lerp(kGreen, kCream, 0.74)!,
  kCream,
];

int heatLevel(int count) => count == 0
    ? 0
    : count == 1
    ? 1
    : count <= 3
    ? 2
    : count <= 5
    ? 3
    : 4;

/// One month at a time. Swipe or use the arrows to see the others.
class MonthCalendar extends StatefulWidget {
  const MonthCalendar({super.key, required this.store});

  final TaskStore store;

  @override
  State<MonthCalendar> createState() => _MonthCalendarState();
}

class _MonthCalendarState extends State<MonthCalendar> {
  // Last year, this year and next year: 12 months each.
  static const _count = 36;
  final int _firstYear = DateTime.now().year - 1;
  late int _page = 12 + DateTime.now().month - 1;
  late final _controller = PageController(initialPage: _page);
  DateTime _selected = daysAgo(0);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _go(int page) => _controller.animateToPage(page,
      duration: const Duration(milliseconds: 350), curve: Curves.easeOutCubic);

  @override
  Widget build(BuildContext context) {
    final shown = DateTime(_firstYear, _page + 1);
    final count = widget.store.completedOn(_selected);
    final due = widget.store.tasksOn(_selected).length;

    return Box(
      color: kGreen,
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GlassButton(
                icon: Icons.chevron_left,
                tooltip: 'Previous month',
                onTap: _page > 0 ? () => _go(_page - 1) : null,
              ),
              Expanded(
                child: Text(
                    '${kMonthNames[shown.month - 1]} ${shown.year}'
                        .toUpperCase(),
                    textAlign: TextAlign.center,
                    style: heading(22)),
              ),
              GlassButton(
                icon: Icons.chevron_right,
                tooltip: 'Next month',
                onTap: _page < _count - 1 ? () => _go(_page + 1) : null,
              ),
            ],
          ),
          const SizedBox(height: 14),
          LayoutBuilder(
            builder: (context, box) {
              const labelWidth = 34.0;
              final cell = math.min((box.maxWidth - labelWidth) / 6, 44.0);
              return SizedBox(
                height: cell * 7,
                child: PageView.builder(
                  controller: _controller,
                  itemCount: _count,
                  onPageChanged: (p) => setState(() => _page = p),
                  itemBuilder: (context, p) => _month(
                      DateTime(_firstYear, p + 1), cell, labelWidth),
                ),
              );
            },
          ),
          const SizedBox(height: 12),
          Text(
            '${_selected.day} ${kMonthNames[_selected.month - 1]}: '
                '$count completed, $due due',
            style: const TextStyle(fontWeight: FontWeight.w400),
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Text('Less', style: TextStyle(color: cream(0.7), fontSize: 12)),
              for (final c in kHeat)
                Container(
                  width: 13,
                  height: 13,
                  margin: const EdgeInsets.only(left: 4),
                  decoration: BoxDecoration(
                      color: c, borderRadius: BorderRadius.circular(3)),
                ),
              const SizedBox(width: 6),
              Text('More', style: TextStyle(color: cream(0.7), fontSize: 12)),
            ],
          ),
        ],
      ),
    );
  }

  /// GitHub layout: weekdays run down, weeks run across.
  Widget _month(DateTime month, double cell, double labelWidth) {
    final offset = month.weekday - 1;
    final length = DateTime(month.year, month.month + 1, 0).day;
    final weeks = ((offset + length) / 7).ceil();

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        SizedBox(
          width: labelWidth,
          child: Column(
            children: [
              for (final name in kDayNames)
                SizedBox(
                  height: cell,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(name,
                        style: TextStyle(color: cream(0.7), fontSize: 11)),
                  ),
                ),
            ],
          ),
        ),
        for (var w = 0; w < weeks; w++)
          Column(
            children: [
              for (var d = 0; d < 7; d++)
                _cell(month, w * 7 + d - offset + 1, length, cell),
            ],
          ),
      ],
    );
  }

  Widget _cell(DateTime month, int number, int length, double size) {
    if (number < 1 || number > length) return SizedBox.square(dimension: size);
    final date = DateTime(month.year, month.month, number);
    final level = heatLevel(widget.store.completedOn(date));
    final isToday = dayKey(date) == dayKey(DateTime.now());
    final isSelected = dayKey(date) == dayKey(_selected);
    final ink = level >= 2 ? kBrown : kCream;

    return GestureDetector(
      onTap: () => setState(() => _selected = date),
      child: SizedBox.square(
        dimension: size,
        child: AnimatedScale(
          scale: isSelected ? 1.08 : 0.9,
          duration: const Duration(milliseconds: 200),
          child: DecoratedBox(
            decoration: BoxDecoration(
                color: kHeat[level], borderRadius: BorderRadius.circular(8)),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text('$number',
                    style: TextStyle(
                        color: ink,
                        fontSize: 12,
                        fontWeight:
                        isSelected ? FontWeight.w500 : FontWeight.w400)),
                if (isToday)
                  Container(
                    width: 6,
                    height: 6,
                    decoration: const BoxDecoration(
                        color: kSky, shape: BoxShape.circle),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}