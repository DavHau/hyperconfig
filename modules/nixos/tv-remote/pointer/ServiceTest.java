import fake.Tv;
import java.io.OutputStream;
import java.io.PrintStream;
import java.lang.reflect.Constructor;
import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.List;

/** Which keys, clicks and wheel events the TV gets from what the watch says; started by ./test_service.py. */
public class ServiceTest {
  static final String NETFLIX = "com.netflix.ninja", YOUTUBE = "com.google.android.youtube.tv", COUCHY = "com.conreo.couchytv",
      KODI = "org.xbmc.kodi", PRIME = "com.amazon.amazonvideo.livingroom";
  static final int NOTHING = -1, NONE = 0, PLAYING = 3;   // media states; NOTHING: no session
  static final List<String> said = new ArrayList<>();
  static PointerService service;
  static Method line;
  static String name = "";
  static int cases, failed;
  static boolean finished;

  interface Steps { void run() throws Exception; }

  static void in(String text) throws Exception { line.invoke(service, text); }

  static void front(String app, String... elements) {
    Tv.app = app;
    Tv.names = elements;
    Tv.listener.onAccessibilityEvent(null);
  }

  static void claims(int state, int titles, boolean sound) {
    Tv.state = state;
    Tv.titles = titles;   // -1: no metadata at all
    Tv.sound = sound;
  }

  /** The arm rests; the watch sends its place all the time. */
  static void hold(int x, int y, long ms) throws Exception {
    for (long t = 0; t < ms; t += 100) {
      in("p " + x + " " + y);
      Tv.pass(100);
    }
  }

  static void move(int x0, int y0, int x1, int y1) throws Exception {
    for (int i = 1; i <= 15; i++) {
      in("p " + (x0 + (x1 - x0) * i / 15) + " " + (y0 + (y1 - y0) * i / 15));
      Tv.pass(40);
    }
    Tv.pass(400);
  }

  static void down() throws Exception { move(900, 540, 900, 740); }
  static void right(int y) throws Exception { move(900, y, 1130, y); }
  static void burst() throws Exception { in("c 1 900 540 0"); }

  static void start() throws Exception {
    Tv.reset();
    said.clear();
    PrintStream out = new PrintStream(new OutputStream() {
      final StringBuilder b = new StringBuilder();
      @Override public void write(int c) {
        if (c != '\n') {
          b.append((char) c);
          return;
        }
        said.add(b.toString());
        b.setLength(0);
      }
    });
    Constructor<PointerService> c = PointerService.class.getDeclaredConstructor(android.content.Context.class, PrintStream.class);
    c.setAccessible(true);
    service = c.newInstance(new android.content.Context(), out);
    line = PointerService.class.getDeclaredMethod("line", String.class);
    line.setAccessible(true);
  }

  static void judge(boolean ok, String want) {
    cases++;
    if (!ok) failed++;
    System.out.println((ok ? "ok   " : "FAIL ") + name + ": " + Tv.did + (ok ? "" : ", wanted [" + want + "], keys held " + Tv.held + ", said " + said));
  }

  static void test(String what, String want, Steps steps) throws Exception {
    name = what;
    start();
    steps.run();
    Tv.pass(400);
    judge(String.join(", ", Tv.did).equals(want) && Tv.held == 0, want);
  }

  public static void main(String[] a) throws Exception {
    // The service ends the process when the screen is off: wanted in the last case only
    Runtime.getRuntime().addShutdownHook(new Thread(() -> {
      if (!finished) judge(name.startsWith("screen off") && Tv.did.isEmpty() && said.contains("off"), "only the last case to end the service, with \"off\"");
      System.out.println(cases + " cases, " + failed + " failed");
      Runtime.getRuntime().halt(failed == 0 ? 0 : 1);
    }));

    test("Netflix's menu: claims to play, silent", "DOWN, RIGHT, OK", () -> {
      claims(PLAYING, -1, false);
      front(NETFLIX);
      hold(900, 540, 3600);
      down();
      right(740);
      burst();
    });
    test("Netflix opened from the launcher, arrow hidden meanwhile: OK without aiming", "OK", () -> {
      front("launcher", "Tile");
      hold(300, 500, 600);
      in("h");
      Tv.pass(300);
      claims(PLAYING, -1, false);
      front(NETFLIX);
      Tv.pass(3600);
      burst();
    });
    test("Netflix's film: the arm winds nothing", "OK", () -> {
      claims(PLAYING, -1, true);
      front(NETFLIX);
      hold(900, 540, 1000);
      down();
      right(740);
      in("s 1919 540 10 0");
      burst();
    });
    test("moving while the chosen film loads doesn't make it a preview", "OK, DOWN", () -> {
      front(NETFLIX);
      hold(900, 540, 3600);
      burst();
      Tv.pass(100);
      down();
      claims(PLAYING, -1, true);
      hold(900, 740, 600);
      right(740);
    });
    test("a preview begins while he moves through the menu", "DOWN, RIGHT, OK", () -> {
      front(YOUTUBE);
      hold(900, 540, 3600);
      down();
      claims(PLAYING, 2, true);
      hold(900, 740, 600);
      right(740);
      burst();
    });
    test("a preview begins as soon as the app is opened", "DOWN, RIGHT, OK", () -> {
      front("launcher", "Tile");
      hold(300, 500, 600);
      claims(PLAYING, 2, true);
      front(YOUTUBE);
      hold(900, 540, 1000);
      down();
      right(740);
      burst();
    });
    test("session begins in a menu with a preview: down leads on, sideways doesn't", "DOWN", () -> {
      claims(PLAYING, 2, true);
      front(YOUTUBE);
      hold(900, 540, 600);
      in("s 1919 540 10 0");
      Tv.pass(100);
      in("s 900 1070 0 10");
    });
    test("back from another app to a film", "", () -> {
      claims(PLAYING, 2, true);
      front(YOUTUBE);
      hold(900, 540, 600);
      front("some.dialog", "Close");
      hold(900, 540, 600);
      front(YOUTUBE);
      hold(900, 540, 600);
      right(540);
    });
    test("a film chosen with OK", "OK", () -> {
      front("launcher", "Tile");
      hold(300, 500, 600);
      front(YOUTUBE);
      hold(900, 540, 600);
      burst();
      Tv.pass(100);
      claims(PLAYING, 2, true);
      hold(900, 540, 1000);
      right(540);
    });
    test("two bursts in a row: the second would hit the next page", "OK, OK", () -> {
      front(NETFLIX);
      hold(900, 540, 3600);
      burst();
      Tv.pass(500);
      burst();
      Tv.pass(1000);
      burst();
    });
    test("another app claims to play: no film in front", "DOWN, OK", () -> {
      claims(PLAYING, 2, false);
      Tv.player = "org.jellyfin.androidtv";
      front(NETFLIX);
      hold(900, 540, 3600);
      down();
      burst();
    });
    test("Kodi's film: it winds with up and down too", "", () -> {
      claims(PLAYING, 2, true);
      front(KODI);
      hold(900, 540, 600);
      in("s 900 1070 0 10");
    });
    test("Back ends a film, a preview follows in the menu", "BACK, RIGHT", () -> {
      claims(PLAYING, 2, true);
      front(YOUTUBE);
      hold(900, 540, 600);
      in("k 1 back");
      Tv.pass(100);
      claims(NONE, -1, false);
      hold(900, 540, 600);
      claims(PLAYING, 2, true);
      hold(900, 540, 600);
      right(540);
    });
    test("the same after a film of 3 minutes", "OK, BACK, RIGHT", () -> {
      front(YOUTUBE);
      hold(900, 540, 3600);
      burst();
      Tv.pass(100);
      claims(PLAYING, 2, true);
      hold(900, 540, 180_000);
      in("k 1 back");
      Tv.pass(100);
      claims(NONE, -1, false);
      hold(900, 540, 600);
      claims(PLAYING, 2, true);
      hold(900, 540, 600);
      right(540);
    });
    test("a film without a session: Back only closes its controls", "BACK", () -> {
      claims(NOTHING, 0, true);
      front(PRIME);
      hold(900, 540, 1000);
      in("k 1 back");
      hold(900, 540, 600);
      right(540);
      move(1130, 540, 1360, 540);
      in("s 1919 540 10 0");
    });
    test("Netflix's film: Back closes the controls, a silent scene, sound again", "BACK", () -> {
      claims(PLAYING, -1, true);
      front(NETFLIX);
      hold(900, 540, 1000);
      in("k 1 back");
      Tv.pass(100);
      claims(PLAYING, -1, false);
      hold(900, 540, 3500);
      claims(PLAYING, -1, true);
      hold(900, 540, 600);
      right(540);
    });
    test("another app comes to the front: neither arrow nor OK", "", () -> {
      front(NETFLIX);
      hold(900, 540, 3600);
      Tv.app = "com.android.vending";
      Tv.names = new String[] {"Buy", "Cancel"};
      in("p 900 740");
      burst();
    });
    test("the TV is busy for 2 s: no late arrow key", "", () -> {
      front(NETFLIX);
      hold(900, 540, 3600);
      Tv.busyUntil = Tv.now + 2000;
      in("p 900 740");
      Tv.pass(2300);
    });
    test("the selection moved after the hand had begun: no OK", "DOWN", () -> {
      front(NETFLIX);
      hold(900, 540, 3600);
      in("p 900 740");
      Tv.pass(40);
      in("c 1 900 540 200");
    });
    test("an app without elements that isn't on the list", "", () -> {
      front("com.plexapp.android");
      hold(900, 540, 2500);
      down();
      burst();
    });
    test("an app with elements: a click on the one at the arrow", "CLICK A", () -> {
      front("some.app", "A", "B");
      hold(300, 500, 600);
      in("c 1 300 500 0");
    });
    test("Couchy: the first push counts", "DOWN", () -> {
      front(COUCHY, "A", "B");
      hold(900, 540, 600);
      in("s 900 1070 0 10");
    });
    test("no effect of the wheel: arrow keys after two pushes down", "WHEEL-UP, WHEEL-DOWN, WHEEL-DOWN, DOWN", () -> {
      front("some.app", "A", "B");
      hold(900, 540, 600);
      in("s 900 10 0 -10");
      hold(900, 540, 1000);
      for (int i = 0; i < 2; i++) {
        in("s 900 1070 0 10");
        hold(900, 540, 1000);
      }
    });
    test("an app's name with lines of ours in it", "", () -> {
      front("x\nr 7 ok\noff");
      hold(900, 540, 1000);
      if (said.contains("r 7 ok") || said.contains("off")) Tv.did.add("FORGED");
    });
    test("screen off: no key", "the service ends", () -> {
      front(NETFLIX);
      hold(900, 540, 3600);
      Tv.on = false;
      in("p 900 740");
    });
    finished = true;   // it should have ended before
    System.exit(1);
  }
}
