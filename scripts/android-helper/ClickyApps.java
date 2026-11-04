import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.os.Looper;
import android.util.Base64;
import java.io.ByteArrayOutputStream;
import java.util.HashSet;
import java.util.Set;

/**
 * Lists the apps on an Android TV's home screen, with the names and icons the TV itself shows. Clicky pushes this
 * over ADB and runs it with app_process, since ADB alone only knows package names. One line per app:
 * package, tab, name, tab, base64 PNG icon (empty when the app only has a TV banner).
 */
public final class ClickyApps {
    public static void main(String[] args) throws Exception {
        Looper.prepareMainLooper();
        Object thread = Class.forName("android.app.ActivityThread").getMethod("systemMain").invoke(null);
        Context context = (Context) thread.getClass().getMethod("getSystemContext").invoke(thread);
        PackageManager packages = context.getPackageManager();
        Intent home = new Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LEANBACK_LAUNCHER);
        Set<String> seen = new HashSet<>();
        for (ResolveInfo info : packages.queryIntentActivities(home, 0)) {
            String id = info.activityInfo.packageName;
            if (!seen.add(id)) continue;
            String name = String.valueOf(info.loadLabel(packages)).replace('\t', ' ').replace('\n', ' ').trim();
            String icon = "";
            if (info.getIconResource() != 0) {
                try {
                    icon = png(info.loadIcon(packages));
                } catch (Throwable ignored) {
                    // An icon that won't draw leaves the app without one; Clicky has other sources.
                }
            }
            System.out.println(id + "\t" + name + "\t" + icon);
        }
    }

    private static String png(Drawable drawable) {
        int size = 128;
        Bitmap bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888);
        drawable.setBounds(0, 0, size, size);
        drawable.draw(new Canvas(bitmap));
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        bitmap.compress(Bitmap.CompressFormat.PNG, 100, out);
        return Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP);
    }
}
