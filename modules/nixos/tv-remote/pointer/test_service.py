"""PointerService.java, unmodified, against stand-ins for the Android classes it uses: python3 test_service.py [service.java].

Needs a JDK, no Android SDK (./dex.nix compiles the service against the real one). ./ServiceTest.java has the cases. Time is
simulated and everything runs on one thread, so a busy host changes nothing; what the threads do to each other isn't tested.
"""

import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).parent

# The TV: what is in front, what it claims to play (`player`: another app does), and what was injected. fake.Tv.pass() lets time go by.
TV = """
  public static String app, player; public static String[] names; public static int state, titles; public static boolean sound, on;
  public static UiAutomation.OnAccessibilityEventListener listener;
  public static final List<String> did = new ArrayList<>();
  public static int held;
  static final long UP = 1_000_000_000;   // since the TV's start; just after it, a time not yet set can pass for a recent one
  public static long now, busyUntil;
  record Task(long due, long n, Runnable run) {}
  static long count;
  static final PriorityQueue<Task> tasks = new PriorityQueue<>(Comparator.comparingLong(Task::due).thenComparingLong(Task::n));
  public static void reset() {
    app = "launcher"; player = null; names = new String[] {"Tile"}; state = -1; titles = 0; sound = false; on = true;
    did.clear(); tasks.clear(); held = 0; busyUntil = 0; now = UP;
  }
  public static void later(Runnable r, long ms) { tasks.add(new Task(now + ms, count++, r)); }
  public static void pass(long ms) {
    long end = now + ms;
    while (!tasks.isEmpty()) {
      long at = Math.max(tasks.peek().due(), busyUntil);
      if (at > end) break;
      now = Math.max(now, at);
      tasks.poll().run().run();
    }
    now = end;
  }
  public static void injected(InputEvent e) {
    if (!on) did.add("SCREEN-OFF");
    if (!(e instanceof KeyEvent k)) { did.add(((MotionEvent) e).up > 0 ? "WHEEL-UP" : "WHEEL-DOWN"); return; }
    held += k.action == KeyEvent.ACTION_DOWN ? 1 : -1;
    if (k.action != KeyEvent.ACTION_DOWN) return;
    did.add(switch (k.code) {
      case KeyEvent.KEYCODE_BACK -> "BACK"; case KeyEvent.KEYCODE_DPAD_CENTER -> "OK";
      case KeyEvent.KEYCODE_DPAD_UP -> "UP"; case KeyEvent.KEYCODE_DPAD_DOWN -> "DOWN";
      case KeyEvent.KEYCODE_DPAD_LEFT -> "LEFT"; case KeyEvent.KEYCODE_DPAD_RIGHT -> "RIGHT";
      case KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE -> "PLAY_PAUSE"; default -> "KEY" + k.code; });
  }
"""

NODE = """
  public static final int ACTION_CLICK = 16;
  final int i;   // -1: the window, else its element of that number
  public AccessibilityNodeInfo(int i) { this.i = i; }
  public CharSequence getPackageName() { return Tv.app; }
  public CharSequence getText() { return i < 0 ? null : Tv.names[i]; }
  public CharSequence getContentDescription() { return null; }
  public boolean isVisibleToUser() { return true; }
  public boolean isClickable() { return i >= 0; }
  public boolean isEnabled() { return true; }
  public boolean refresh() { return true; }
  public boolean performAction(int a) { Tv.did.add("CLICK " + Tv.names[i]); return true; }
  public void getBoundsInScreen(Rect r) { r.set(200 + i * 300, 400, 480 + i * 300, 700); }
  public int getChildCount() { return i < 0 ? Tv.names.length : 0; }
  public AccessibilityNodeInfo getChild(int k) { return new AccessibilityNodeInfo(k); }
  public boolean equals(Object o) { return o instanceof AccessibilityNodeInfo n && n.i == i; }
  public int hashCode() { return i; }
"""

RECT = """
  public int left, top, right, bottom;
  public void set(int l, int t, int r, int b) { left = l; top = t; right = r; bottom = b; }
  public boolean intersect(int l, int t, int r, int b) {
    if (left >= r || l >= right || top >= b || t >= bottom) return false;
    set(Math.max(left, l), Math.max(top, t), Math.min(right, r), Math.min(bottom, b));
    return true;
  }
  public int width() { return right - left; }
  public int height() { return bottom - top; }
  public boolean contains(Rect o) { return left <= o.left && top <= o.top && right >= o.right && bottom >= o.bottom; }
  public boolean equals(Object o) { return o instanceof Rect q && left == q.left && top == q.top && right == q.right && bottom == q.bottom; }
  public int hashCode() { return left; }
"""

# class -> body; "class X extends Y" and the like where it is more than a plain class
CLASSES = {
    "fake.Tv": TV,
    "android.accessibilityservice.AccessibilityServiceInfo": "public int flags; public static final int FLAG_REQUEST_TOUCH_EXPLORATION_MODE = 4;",
    "android.app.IUiAutomationConnection": ("interface IUiAutomationConnection", ""),
    "android.app.UiAutomationConnection": ("class UiAutomationConnection implements IUiAutomationConnection", ""),
    "android.app.UiAutomation": """
  public static final int FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES = 1;
  public interface OnAccessibilityEventListener { void onAccessibilityEvent(Object e); }
  public UiAutomation(Looper l, IUiAutomationConnection c) {}
  public void connect(int f) {}
  public AccessibilityServiceInfo getServiceInfo() { return new AccessibilityServiceInfo(); }
  public void setServiceInfo(AccessibilityServiceInfo i) {}
  public void setOnAccessibilityEventListener(OnAccessibilityEventListener l) { Tv.listener = l; }
  public boolean clearCache() { return true; }
  public AccessibilityNodeInfo getRootInActiveWindow() { return new AccessibilityNodeInfo(-1); }
  public boolean injectInputEvent(InputEvent e, boolean sync) { Tv.injected(e); return true; }
""",
    "android.content.Context": """
  public Context createPackageContext(String p, int f) { return this; }
  public Context createDisplayContext(Object d) { return this; }
  public <T> T getSystemService(Class<T> k) {
    try { return k.getDeclaredConstructor().newInstance(); } catch (ReflectiveOperationException e) { throw new IllegalStateException(e); }
  }
""",
    "android.graphics.Canvas": """
  public void drawRoundRect(float l, float t, float r, float b, float x, float y, Paint p) {}
  public void drawText(String s, float x, float y, Paint p) {}
  public void translate(float x, float y) {}
  public void drawPath(Path a, Paint b) {}
""",
    "android.graphics.Color": "public static final int WHITE = -1, BLACK = 0xff000000;",
    "android.graphics.Paint": """
  public static final int ANTI_ALIAS_FLAG = 1;
  public enum Style { STROKE }
  public enum Align { CENTER }
  public Paint(int f) {}
  public void setColor(int c) {}
  public void setStyle(Style s) {}
  public void setStrokeWidth(float w) {}
  public void setTextSize(float s) {}
  public void setTextAlign(Align a) {}
""",
    "android.graphics.Path": "public void lineTo(float x, float y) {} public void close() {}",
    "android.graphics.PixelFormat": "public static final int TRANSLUCENT = -3;",
    "android.graphics.Rect": RECT,
    "android.hardware.display.DisplayManager": "public Object getDisplay(int i) { return this; }",
    "android.media.AudioManager": "public boolean isMusicActive() { return Tv.sound; }",
    "android.media.MediaMetadata": "public int size() { return Tv.titles; }",
    "android.media.session.MediaController": """
  public String getPackageName() { return Tv.player == null ? Tv.app : Tv.player; }
  public PlaybackState getPlaybackState() { return Tv.state < 0 ? null : new PlaybackState(); }
  public MediaMetadata getMetadata() { return Tv.titles < 0 ? null : new MediaMetadata(); }
""",
    "android.media.session.MediaSessionManager": "public List<MediaController> getActiveSessions(Object o) { return List.of(new MediaController()); }",
    "android.media.session.PlaybackState": """
  public static final int STATE_NONE = 0, STATE_STOPPED = 1, STATE_PAUSED = 2, STATE_PLAYING = 3, STATE_BUFFERING = 6, STATE_ERROR = 7;
  public int getState() { return Tv.state; }
""",
    "android.os.Handler": """
  public Handler(Looper l) {}
  public boolean post(Runnable r) { return postDelayed(r, 0); }
  public boolean postDelayed(Runnable r, long ms) { Tv.later(r, ms); return true; }
""",
    "android.os.HandlerThread": "public HandlerThread(String n) {} public void start() {} public Looper getLooper() { return new Looper(); }",
    "android.os.Looper": """
  public static Looper getMainLooper() { return new Looper(); }
  public static void prepareMainLooper() {}
  public static void loop() {}
""",
    "android.os.PowerManager": "public boolean isInteractive() { return Tv.on; }",
    "android.os.SystemClock": "public static long uptimeMillis() { return Tv.now; }",
    "android.view.InputDevice": "public static final int SOURCE_KEYBOARD = 257, SOURCE_MOUSE = 8194;",
    "android.view.InputEvent": ("abstract class InputEvent", ""),
    "android.view.KeyEvent": ("class KeyEvent extends InputEvent", """
  public static final int ACTION_DOWN = 0, ACTION_UP = 1, KEYCODE_BACK = 4, KEYCODE_DPAD_UP = 19, KEYCODE_DPAD_DOWN = 20, KEYCODE_DPAD_LEFT = 21,
      KEYCODE_DPAD_RIGHT = 22, KEYCODE_DPAD_CENTER = 23, KEYCODE_VOLUME_UP = 24, KEYCODE_VOLUME_DOWN = 25, KEYCODE_MEDIA_PLAY_PAUSE = 85;
  public final int action, code;
  public KeyEvent(long down, long at, int action, int code, int r, int m, int d, int s, int f, int src) { this.action = action; this.code = code; }
"""),
    "android.view.MotionEvent": ("class MotionEvent extends InputEvent", """
  public static final int TOOL_TYPE_MOUSE = 3, AXIS_HSCROLL = 10, AXIS_VSCROLL = 9, ACTION_SCROLL = 8;
  public static class PointerProperties { public int id, toolType; }
  public static class PointerCoords { public float x, y, up; public void setAxisValue(int a, float v) { if (a == AXIS_VSCROLL) up = v; } }
  public float up;
  public static MotionEvent obtain(long a, long b, int c, int d, PointerProperties[] e, PointerCoords[] f, int g, int h, float i, float j, int k, int l,
      int m, int n) {
    MotionEvent made = new MotionEvent();
    made.up = f[0].up;
    return made;
  }
  public void recycle() {}
"""),
    "android.view.View": """
  public View(Context c) {}
  public void postInvalidate() {}
  public void postInvalidateDelayed(long ms) {}
  public void postInvalidateOnAnimation() {}
  protected void onDraw(Canvas c) {}
""",
    "android.view.WindowManager": """
  public static class LayoutParams {
    public static final int FLAG_NOT_FOCUSABLE = 8, FLAG_NOT_TOUCHABLE = 16, FLAG_LAYOUT_NO_LIMITS = 512, FLAG_LAYOUT_IN_SCREEN = 256,
        FLAG_HARDWARE_ACCELERATED = 1 << 24;
    public LayoutParams(int w, int h, int type, int flags, int format) {}
    public void setTitle(CharSequence s) {}
  }
  public void addView(View v, LayoutParams p) {}
""",
    "android.view.accessibility.AccessibilityNodeInfo": NODE,
}


def main():
    service = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "PointerService.java"
    imports = "import java.util.*;\n" + "".join(f"import {n};\n" for n in CLASSES)
    with tempfile.TemporaryDirectory() as tmp:
        src, out = Path(tmp) / "src", Path(tmp) / "out"
        for name, body in CLASSES.items():
            package, _, short = name.rpartition(".")
            head, body = body if isinstance(body, tuple) else (f"class {short}", body)
            f = src / (name.replace(".", "/") + ".java")
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(f"package {package};\n{imports}public {head} {{\n{body}\n}}\n")
        (src / "PointerService.java").write_bytes(service.read_bytes())
        (src / "ServiceTest.java").write_bytes((HERE / "ServiceTest.java").read_bytes())
        subprocess.run(["javac", "-nowarn", "-Xlint:none", "-encoding", "UTF-8", "-d", out, *src.rglob("*.java")], check=True)
        sys.exit(subprocess.run(["java", "-cp", out, "ServiceTest"], timeout=300).returncode)


if __name__ == "__main__":
    main()
