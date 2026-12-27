import android.accessibilityservice.AccessibilityServiceInfo;
import android.app.UiAutomation;
import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.hardware.display.DisplayManager;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.PowerManager;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowManager;
import android.view.accessibility.AccessibilityNodeInfo;
import java.io.BufferedReader;
import java.io.File;
import java.io.InputStreamReader;
import java.io.PrintStream;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;

/**
 * The TV's end of the watch's pointer. Runs as the adb shell user, started over adb and living only as long as that
 * stream: it opens no port, installs nothing, and leaves no key pressed, since every key goes down and up in one step.
 *
 * It draws its own arrow, frames the element that a click would hit, and activates exactly that one through
 * the accessibility tree: a mouse click only moves the focus in SmartTube and does nothing in Nuvio.
 *
 * Lines in (anything else is ignored):
 *   p X Y         arrow to this place, shown        h             arrow hidden
 *   a X Y         the same without a frame: the arm has not aimed yet, a click hits nothing
 *   c N X Y AGO   click where it was AGO ms before  s X Y DX DY   scroll there, in wheel notches
 *   k N NAME      one of KEYS, or `again`: text     t N           answer (to measure the way)
 * Lines out: ready | broken WHY | off (the screen; the end) | r N ok|none|changed|failed | e N | m PACKAGE STATE (media state, 3 = playing, -1 = no session)
 */
public final class PointerService {
  private static final int W = 1920, H = 1080;
  private static final int SNAP = 40, TIE = 15;
  private static final long QUIET_MS = 5000;   // nothing heard: hide the arrow
  private static final long GONE_MS = 15000;   // still nothing: the connection died without an end
  private static final long BUSY_MS = 15000;
  private static final long STIR_MS = 1500;    // so long the page may still be moving
  private static final String SMARTTUBE = "org.smarttube.stable";
  private static final long LATE_MS = 500, AGAIN_MS = 3000;
  private static final float NOTCHES = 3.3f;
  private static final int FAST = 1200;        // pixels a second: no frame meanwhile

  private static final class Element {
    AccessibilityNodeInfo node;
    final Rect box = new Rect();
    int order;
    String name = "";   // all text in it: a list may show another film with the same node in the same place

    boolean same(Element o) { return o != null && box.equals(o.box) && name.equals(o.name) && node.equals(o.node); }
  }

  private static final class Page {
    long at;
    boolean read;   // false: the reading failed, so nothing is known about it
    List<Element> elements = new ArrayList<>();
    final List<String> texts = new ArrayList<>();   // while reading: all so far
  }

  private final PrintStream out;
  private final UiAutomation ui;
  private final Handler draw, tree;
  private final MediaSessionManager media;
  private final PowerManager power;
  private final View view;
  private final ArrayDeque<Page> pages = new ArrayDeque<>();   // guarded by itself, newest last
  private volatile boolean shown, aimed;
  private volatile int x = W / 2, y = H / 2;
  private volatile Element target;
  private volatile long stirred = -STIR_MS;   // the last scroll or key
  private volatile long heard = SystemClock.uptimeMillis(), movedAt, fastAt, againAt = -AGAIN_MS;
  private float shake;
  private static boolean fonts;
  private String lastMedia = "", front = "";
  private float pushed;
  private int stepCode;
  private long steppedAt;   // tree thread only, like the next
  private boolean quiet;   // no film in front that a push sideways could wind
  private boolean film;   // the app in front plays or has paused; only the tree thread uses it
  private boolean queued;

  // ---- what lies under the arrow

  private void collect(AccessibilityNodeInfo n, Page page, int[] order, int depth) {
    if (n == null || depth > 60 || order[0] > 3000) return;
    order[0]++;
    if (!n.isVisibleToUser()) return;
    int mine = page.texts.size();
    if (n.getText() != null) page.texts.add(n.getText().toString());
    if (n.getContentDescription() != null) page.texts.add(n.getContentDescription().toString());
    Element e = null;
    if (n.isClickable() && n.isEnabled()) {
      e = new Element();
      e.node = n;
      e.order = order[0];
      n.getBoundsInScreen(e.box);
      if (e.box.intersect(0, 0, W, H) && (long) e.box.width() * e.box.height() <= (long) W * H / 2) page.elements.add(e);
    }
    for (int i = 0; i < n.getChildCount(); i++) collect(n.getChild(i), page, order, depth + 1);
    if (e != null) e.name = String.join("|", page.texts.subList(mine, page.texts.size()));
  }

  private static int distance(Rect r, int px, int py) {
    int dx = Math.max(0, Math.max(r.left - px, px - r.right + 1)), dy = Math.max(0, Math.max(r.top - py, py - r.bottom + 1));
    return (int) Math.round(Math.hypot(dx, dy));
  }

  /** Something clickable lies there, also when pick() cannot decide between two entries in it. */
  private static boolean inside(Page page, int px, int py) {
    for (Element e : page.elements) if (distance(e.box, px, py) == 0) return true;
    return false;
  }

  /** The element a click at this point means: the smallest one there, else the nearest if it is close and clear. */
  private static Element pick(Page page, int px, int py, Element before) {
    if (page == null) return null;
    Element in = null, near = null, kept = null;
    int best = SNAP + 1, second = SNAP + 1 + TIE;
    for (Element e : page.elements) {
      int d = distance(e.box, px, py);
      if (d == 0) {
        long a = (long) e.box.width() * e.box.height(), b = in == null ? 0 : (long) in.box.width() * in.box.height();
        if (in == null || a < b || a == b && e.order > in.order) in = e;
      } else if (d <= SNAP + TIE) {
        if (d < best) {
          second = best;
          best = d;
          near = e;
        } else {
          second = Math.min(second, d);
        }
        if (d <= SNAP && e.same(before)) kept = e;
      }
    }
    // SmartTube's open side bar is a button of full height with its entries inside: in the gap between two of them the nearest counts
    boolean gap = in != null && in.box.height() == H && near != null && in.box.contains(near.box);
    if (in != null && !gap) return in;
    if (near == null || second - best >= TIE) return near;
    return kept;
  }

  private Page page(long before) {
    synchronized (pages) {
      Page found = null;
      for (Page p : pages) if (found == null || p.at <= before) found = p;
      return found;
    }
  }

  /** The page read before the newest. */
  private Page earlier() {
    synchronized (pages) {
      Page before = null, newest = null;
      for (Page p : pages) {
        before = newest;
        newest = p;
      }
      return before;
    }
  }

  private void read() {
    queued = false;
    if (shown) {
      Page p = new Page();
      try {
        // Nuvio scrolls without an event for every element: their old places would stay. Not always, it costs 100 to 200 ms.
        if (SystemClock.uptimeMillis() - stirred < STIR_MS) ui.clearCache();
        AccessibilityNodeInfo root = ui.getRootInActiveWindow();
        collect(root, p, new int[1], 0);
        p.read = root != null;
      } catch (RuntimeException e) {   // the page went away meanwhile
        p.elements.clear();
      }
      p.at = SystemClock.uptimeMillis();
      synchronized (pages) {
        pages.addLast(p);
        while (pages.size() > 2 && pages.peekFirst().at < p.at - 2000) pages.removeFirst();
      }
      aim();
    }
    tellMedia();
  }

  /** On a change on the screen at once, otherwise a few times a second. */
  private void schedule(long delay) {
    if (delay == 0) {
      if (queued) return;
      queued = true;
      tree.postDelayed(this::read, 30);
    } else {
      tree.postDelayed(() -> {
        if (!queued) read();
        schedule(delay);
      }, shown && SystemClock.uptimeMillis() - stirred < STIR_MS ? 40 : delay);   // the frame waits for two reads that agree
    }
  }

  private void aim() {
    Element now = shown && aimed ? pick(page(Long.MAX_VALUE), x, y, target) : null;
    if (now != null && SystemClock.uptimeMillis() - stirred < STIR_MS && !now.same(pick(earlier(), x, y, target))) now = null;
    if (now == null ? target != null : !now.same(target)) view.postInvalidate();
    target = now;
  }

  private void tellMedia() {
    String line = "m - -1";
    film = quiet = false;
    front = "";
    try {
      AccessibilityNodeInfo root = ui.getRootInActiveWindow();
      if (root != null && root.getPackageName() != null) {
        front = root.getPackageName().toString();
        int state = -1;
        for (MediaController c : media.getActiveSessions(null)) {
          PlaybackState s = c.getPlaybackState();
          if (c.getPackageName().equals(front) && s != null) state = s.getState();
        }
        line = "m " + front + " " + state;
        // SmartTube: not even while one is loading. The others may keep the session of a film that is over.
        quiet = state == -1 || !front.equals(SMARTTUBE) && (state <= PlaybackState.STATE_STOPPED || state == PlaybackState.STATE_ERROR);
        film = state == PlaybackState.STATE_PLAYING || state == PlaybackState.STATE_PAUSED;
      }
    } catch (RuntimeException e) {
      // unknown is an answer too
    }
    if (!line.equals(lastMedia)) say(lastMedia = line);
  }

  // ---- what the watch asks for

  /** The screen may have gone off meanwhile, and a key could switch it on again. */
  private void needScreen() {
    if (power.isInteractive()) return;
    say("off");
    System.exit(0);
  }

  private static boolean late(long asked) { return SystemClock.uptimeMillis() - asked > LATE_MS; }

  private String click(int px, int py, long ago, long asked) {
    if (late(asked)) return "failed";
    if (!shown || !aimed) return "none";
    Page seen = page(asked - ago);
    if (seen == null || !seen.read) return "none";
    Element then = pick(seen, px, py, target);
    // Beside every button of a film: play/pause
    if (then == null) return !film || inside(seen, px, py) ? "none" : press(KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE) ? "ok" : "failed";
    if (asked - stirred < STIR_MS && !then.same(target)) return "changed";   // no frame there yet
    Element now = pick(page(Long.MAX_VALUE), px, py, then);
    if (!then.same(now) || !now.node.refresh()) return "changed";
    Rect r = new Rect();
    now.node.getBoundsInScreen(r);
    if (!r.intersect(0, 0, W, H) || !r.equals(now.box) || !now.node.isVisibleToUser()) return "changed";
    if (!now.node.performAction(AccessibilityNodeInfo.ACTION_CLICK)) return "failed";
    stirred = SystemClock.uptimeMillis();
    return "ok";
  }

  private static int key(String name) {
    switch (name) {
      case "back": return KeyEvent.KEYCODE_BACK;
      case "playpause": return KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE;
      case "louder": return KeyEvent.KEYCODE_VOLUME_UP;
      case "quieter": return KeyEvent.KEYCODE_VOLUME_DOWN;
      case "up": return KeyEvent.KEYCODE_DPAD_UP;
      case "down": return KeyEvent.KEYCODE_DPAD_DOWN;
      case "left": return KeyEvent.KEYCODE_DPAD_LEFT;
      case "right": return KeyEvent.KEYCODE_DPAD_RIGHT;
      case "ok": return KeyEvent.KEYCODE_DPAD_CENTER;
      default: return 0;
    }
  }

  private boolean press(int code) {
    long t = stirred = SystemClock.uptimeMillis();
    boolean down = ui.injectInputEvent(new KeyEvent(t, t, KeyEvent.ACTION_DOWN, code, 0, 0, -1, 0, 0, InputDevice.SOURCE_KEYBOARD), false);
    boolean up = ui.injectInputEvent(new KeyEvent(t, SystemClock.uptimeMillis(), KeyEvent.ACTION_UP, code, 0, 0, -1, 0, 0, InputDevice.SOURCE_KEYBOARD), false);
    return down && up;
  }

  /** Scrolling by arrow keys: a row at once, then one every NOTCHES, about three a second at full push. */
  private void steps(float dx, float dy) {
    boolean across = Math.abs(dx) > Math.abs(dy);
    float d = across ? dx : dy;
    int code = across ? (d > 0 ? KeyEvent.KEYCODE_DPAD_RIGHT : KeyEvent.KEYCODE_DPAD_LEFT)
        : d > 0 ? KeyEvent.KEYCODE_DPAD_DOWN : KeyEvent.KEYCODE_DPAD_UP;
    if (code != stepCode || stirred - steppedAt > 500) pushed = NOTCHES;
    stepCode = code;
    steppedAt = stirred;
    pushed += Math.abs(d);
    if (pushed < NOTCHES) return;
    pushed = 0;
    press(code);
  }

  private void scroll(int px, int py, float dx, float dy) {
    stirred = SystemClock.uptimeMillis();
    if (!quiet) {
      if (Math.abs(dx) > Math.abs(dy)) return;
      dx = 0;
    }
    if (front.equals(SMARTTUBE)) {   // the wheel moves it by anything between nothing and two rows
      steps(dx, dy);
      return;
    }
    if (front.equals("com.nuvio.tv")) {
      // Seen on the TV: over the picture at the top and at the left edge 12 notches move it by 77 pixels, over the lists by two rows
      px = Math.max(px, 240);
      if (Math.abs(dy) > Math.abs(dx)) py = Math.max(py, 756);
    }
    MotionEvent.PointerProperties id = new MotionEvent.PointerProperties();
    id.id = 0;   // -1 by default, which Android refuses
    id.toolType = MotionEvent.TOOL_TYPE_MOUSE;
    MotionEvent.PointerCoords at = new MotionEvent.PointerCoords();
    at.x = px;
    at.y = py;
    at.setAxisValue(MotionEvent.AXIS_HSCROLL, dx);
    at.setAxisValue(MotionEvent.AXIS_VSCROLL, -dy);
    long t = SystemClock.uptimeMillis();
    MotionEvent e = MotionEvent.obtain(t, t, MotionEvent.ACTION_SCROLL, 1, new MotionEvent.PointerProperties[] {id},
        new MotionEvent.PointerCoords[] {at}, 0, 0, 1, 1, 0, 0, InputDevice.SOURCE_MOUSE, 0);
    ui.injectInputEvent(e, false);
    e.recycle();
  }

  private static int within(String s, int max) { return Math.max(0, Math.min(max, Integer.parseInt(s))); }

  private static float notches(String s) { return Math.max(-3f, Math.min(3f, Integer.parseInt(s) / 10f)); }

  private void show(boolean on) {
    if (on && !shown) {
      synchronized (pages) { pages.clear(); }
      target = null;
      shown = true;
      schedule(0);
    }
    shown = on;
    if (!on) target = null;
    view.postInvalidate();
  }

  private void line(String text) {
    String[] a = text.split(" ");
    final long asked = heard = SystemClock.uptimeMillis();
    switch (a[0]) {
      case "p":
      case "a": {
        int nx = within(a[1], W - 1), ny = within(a[2], H - 1);
        if (shown && Math.hypot(nx - x, ny - y) * 1000 > FAST * Math.max(1, asked - movedAt)) {
          fastAt = asked;
          view.postInvalidateDelayed(120);   // the frame comes back when the arrow rests
        }
        x = nx;
        y = ny;
        aimed = a[0].equals("p");
        movedAt = asked;
        show(true);
        aim();
        break;
      }
      case "h":
        show(false);
        break;
      case "c": {
        int n = Integer.parseInt(a[1]), px = within(a[2], W - 1), py = within(a[3], H - 1), ago = within(a[4], 1000);
        tree.post(() -> {
          needScreen();
          String r = click(px, py, ago, asked);
          if (!r.equals("ok") && shown) {
            shake = 1;
            view.postInvalidate();
          }
          say("r " + n + " " + r);
        });
        break;
      }
      case "s": {
        int px = within(a[1], W - 1), py = within(a[2], H - 1);
        float dx = notches(a[3]), dy = notches(a[4]);
        tree.post(() -> {
          needScreen();
          if (!late(asked)) scroll(px, py, dx, dy);
        });
        break;
      }
      case "k": {
        int n = Integer.parseInt(a[1]), code = key(a[2]);
        if (a[2].equals("again")) {
          againAt = asked;
          view.postInvalidate();
          view.postInvalidateDelayed(AGAIN_MS + 50);
          say("r " + n + " ok");
        }
        if (code != 0) tree.post(() -> {
          needScreen();
          say("r " + n + " " + (!late(asked) && press(code) ? "ok" : "failed"));
        });
        break;
      }
      case "t":
        say("e " + Integer.parseInt(a[1]));
        break;
      default:
    }
  }

  private void say(String line) {
    synchronized (out) {
      out.println(line);
      out.flush();
      if (out.checkError()) System.exit(0);
    }
  }

  // ---- the picture

  private static final class Arrow extends View {
    PointerService s;
    final Paint fill = new Paint(Paint.ANTI_ALIAS_FLAG), line = new Paint(Paint.ANTI_ALIAS_FLAG), frame = new Paint(Paint.ANTI_ALIAS_FLAG);
    final Paint dark = new Paint(Paint.ANTI_ALIAS_FLAG), text = new Paint(Paint.ANTI_ALIAS_FLAG);
    final Path path = new Path();

    Arrow(Context c) {
      super(c);
      fill.setColor(Color.WHITE);
      line.setColor(Color.BLACK);
      line.setStyle(Paint.Style.STROKE);
      line.setStrokeWidth(4);
      frame.setColor(0xffff4080);   // the apps' own focus frames are white
      frame.setStyle(Paint.Style.STROKE);
      frame.setStrokeWidth(6);
      dark.setColor(0xe0101010);
      text.setColor(Color.WHITE);
      text.setTextSize(52);
      text.setTextAlign(Paint.Align.CENTER);
      path.lineTo(0, 58);
      path.lineTo(15, 45);
      path.lineTo(26, 68);
      path.lineTo(37, 63);
      path.lineTo(26, 41);
      path.lineTo(45, 41);
      path.close();
    }

    @Override protected void onDraw(Canvas c) {
      if (s == null) return;
      long now = SystemClock.uptimeMillis();
      if (fonts && now - s.againAt < AGAIN_MS) {
        c.drawRoundRect(W / 2 - 330, H - 190, W / 2 + 330, H - 90, 30, 30, dark);
        c.drawText("Once more to go back", W / 2, H - 123, text);
      }
      if (!s.shown) return;
      Element e = s.target;
      if (e != null && now - s.fastAt > 100) c.drawRoundRect(e.box.left - 5, e.box.top - 5, e.box.right + 5, e.box.bottom + 5, 14, 14, frame);
      float off = 0;
      if (s.shake > 0) {
        off = (float) Math.sin(s.shake * 25) * 14 * s.shake;
        s.shake = Math.max(0, s.shake - 0.05f);
        postInvalidateOnAnimation();
      }
      c.translate(s.x + off, s.y);
      c.drawPath(path, fill);
      c.drawPath(path, line);
    }
  }

  private PointerService(Context system, PrintStream out) throws Exception {
    this.out = out;
    draw = new Handler(Looper.getMainLooper());
    HandlerThread t = new HandlerThread("tree");
    t.start();
    tree = new Handler(t.getLooper());
    HandlerThread link = new HandlerThread("ui");
    link.start();

    // UiAutomation as the `uiautomator` command makes it; there is no public way for a shell process.
    Class<?> connection = Class.forName("android.app.UiAutomationConnection");
    java.lang.reflect.Constructor<?> cc = connection.getDeclaredConstructor();
    cc.setAccessible(true);
    java.lang.reflect.Constructor<UiAutomation> uc =
        UiAutomation.class.getDeclaredConstructor(Looper.class, Class.forName("android.app.IUiAutomationConnection"));
    uc.setAccessible(true);
    ui = uc.newInstance(link.getLooper(), cc.newInstance());
    // 1: other accessibility services stay on
    UiAutomation.class.getMethod("connect", int.class).invoke(ui, UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES);
    AccessibilityServiceInfo info = ui.getServiceInfo();
    info.flags &= ~AccessibilityServiceInfo.FLAG_REQUEST_TOUCH_EXPLORATION_MODE;
    ui.setServiceInfo(info);
    ui.setOnAccessibilityEventListener(e -> tree.post(() -> schedule(0)));

    Context shell = system.createPackageContext("com.android.shell", 0);
    media = shell.getSystemService(MediaSessionManager.class);
    power = shell.getSystemService(PowerManager.class);
    DisplayManager displays = system.getSystemService(DisplayManager.class);
    Context ctx = shell.createDisplayContext(displays.getDisplay(0));
    Arrow arrow = new Arrow(ctx);
    arrow.s = this;
    view = arrow;
    // 2015, a secure system overlay: Android hides the ordinary overlay types of a shell process
    WindowManager.LayoutParams p = new WindowManager.LayoutParams(-1, -1, 2015,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
            | WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS | WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
            | WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED, PixelFormat.TRANSLUCENT);
    p.setTitle("tv-pointer");
    ctx.getSystemService(WindowManager.class).addView(view, p);
    tree.post(() -> schedule(250));
    tree.postDelayed(new Runnable() {
      @Override public void run() {
        needScreen();
        long silent = SystemClock.uptimeMillis() - heard;
        if (silent > GONE_MS) System.exit(0);
        if (shown && silent > QUIET_MS) show(false);
        tree.postDelayed(this, 500);
      }
    }, 500);
  }

  public static void main(String[] args) {
    try {
      run(System.out);
    } catch (Throwable t) {   // by itself it would only reach the TV's log
      System.out.println("broken " + t);
      if (t.getCause() != null) System.out.println("broken " + t.getCause());
      System.exit(1);
    }
  }

  private static void run(PrintStream out) throws Exception {
    // ../tv_play.py is reading the screen, which only one program can do; the watch tries again by itself
    long age = System.currentTimeMillis() - new File("/data/local/tmp/tv-play.busy").lastModified();
    if (age >= 0 && age < BUSY_MS) throw new IllegalStateException("tv_play is at work");
    Looper.prepareMainLooper();
    Class<?> at = Class.forName("android.app.ActivityThread");
    at.getMethod("initializeMainlineModules").invoke(null);   // or the media sessions have no service behind them
    Context system = (Context) at.getMethod("getSystemContext").invoke(at.getMethod("systemMain").invoke(null));
    try {   // an app gets them from its start; drawing text without them aborts the process
      Class.forName("android.graphics.Typeface").getMethod("loadPreinstalledSystemFontMap").invoke(null);
      fonts = true;
    } catch (ReflectiveOperationException e) {
      out.println("nofonts " + e);   // then without the text
    }
    PointerService service = new PointerService(system, out);
    Thread in = new Thread(() -> {
      try (BufferedReader r = new BufferedReader(new InputStreamReader(System.in), 512)) {
        for (String l; (l = r.readLine()) != null;) {
          try {
            service.line(l);
          } catch (RuntimeException e) {
            // not one of ours
          }
        }
      } catch (java.io.IOException e) {
        // the same as its end
      }
      System.exit(0);   // takes the window and the accessibility link with it
    }, "in");
    in.start();
    service.say("ready");
    Looper.loop();
  }
}
