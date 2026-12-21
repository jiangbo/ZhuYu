// 修改后在 ZhuYu 根目录重新生成 sdk/classes.dex，与源码一同提交。
// 需要 JDK 和 Android SDK，先将 ANDROID_HOME 指向 SDK 根目录。
// 在 Bash 中执行以下命令：
// (
//     set -eu
//     api="$ANDROID_HOME/platforms/android-36/android.jar"
//     out=$(mktemp -d)
//     trap 'rm -r -- "$out"' EXIT
//     javac --release 8 -encoding UTF-8 -g:none -cp "$api" -d "$out" \
//         src/internal/Activity.java
//     "$ANDROID_HOME/build-tools/36.0.0/d8" --release --min-api 26 \
//         --lib "$api" --output sdk "$out"/zhu/*.class
// )

package zhu;

import android.app.NativeActivity;
import android.os.Bundle;
import android.text.Editable;
import android.text.InputType;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.view.inputmethod.InputConnectionWrapper;
import android.view.inputmethod.InputMethodManager;
import android.widget.EditText;

public final class Activity extends NativeActivity {
    private Editor editor;

    // 游戏线程为每次编辑创建独立缓冲，旧控件的延迟事件不会进入新会话。
    private StringBuffer pending;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        fullScreen();
    }

    @Override
    public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (focused) fullScreen();
    }

    @SuppressWarnings("deprecation")
    private void fullScreen() {
        getWindow().getDecorView().setSystemUiVisibility(
            View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY | View.SYSTEM_UI_FLAG_FULLSCREEN |
            View.SYSTEM_UI_FLAG_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_LAYOUT_STABLE |
            View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN |
            View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION);
    }

    public void startTextInput() {
        StringBuffer output = new StringBuffer();
        pending = output;
        runOnUiThread(() -> {
            editor = new Editor(output);
            addContentView(editor, new ViewGroup.LayoutParams(1, 1));
            editor.requestFocus();
            getSystemService(InputMethodManager.class).showSoftInput(editor, 0);
        });
    }

    public void setTextInputRect(float x, float y) {
        runOnUiThread(() -> {
            editor.setX(x);
            editor.setY(y);
        });
    }

    public void stopTextInput() {
        pending = null;
        runOnUiThread(() -> {
            getSystemService(InputMethodManager.class)
                .hideSoftInputFromWindow(editor.getWindowToken(), 0);
            ((ViewGroup) editor.getParent()).removeView(editor);
            editor = null;
        });
    }

    public String pollTextInput() {
        synchronized (pending) {
            if (pending.length() == 0) return null;
            String text = pending.toString();
            pending.setLength(0);
            return text;
        }
    }

    private final class Editor extends EditText {
        private final StringBuffer output;

        Editor(StringBuffer output) {
            super(Activity.this);
            this.output = output;
            setAlpha(0);
            setInputType(InputType.TYPE_CLASS_TEXT |
                InputType.TYPE_TEXT_FLAG_MULTI_LINE);
            setImeOptions(EditorInfo.IME_FLAG_NO_EXTRACT_UI);
            // 保留一个空格，让软键盘在空输入框中也能退格。
            setText(" ");
            setSelection(1);
        }

        @Override
        protected void onTextChanged(CharSequence text, int start, int old, int count) {
            super.onTextChanged(text, start, old, count);
            if (output != null && !" ".contentEquals(text)) post(this::commit);
        }

        @Override
        public InputConnection onCreateInputConnection(EditorInfo info) {
            InputConnection base = super.onCreateInputConnection(info);
            if (base == null) return null;
            return new InputConnectionWrapper(base, false) {
                // 每次退格立即上报，保留占位空格供下一次退格使用。
                private boolean backspace(int before, int after) {
                    if (before != 1 || after != 0 || !atPlaceholder()) return false;
                    output.append('\b');
                    return true;
                }

                @Override
                public boolean deleteSurroundingText(int before, int after) {
                    return backspace(before, after)
                        || super.deleteSurroundingText(before, after);
                }

                @Override
                public boolean deleteSurroundingTextInCodePoints(
                    int before, int after
                ) {
                    return backspace(before, after)
                        || super.deleteSurroundingTextInCodePoints(before, after);
                }

                @Override
                public boolean sendKeyEvent(KeyEvent event) {
                    if (event.getKeyCode() == KeyEvent.KEYCODE_DEL && atPlaceholder()) {
                        if (event.getAction() == KeyEvent.ACTION_DOWN) {
                            output.append('\b');
                            return true;
                        }
                        if (event.getAction() == KeyEvent.ACTION_UP) return true;
                    }
                    return super.sendKeyEvent(event);
                }

                @Override
                public boolean finishComposingText() {
                    // 有些键盘结束组词时只移除标记，文字本身没有变化。
                    boolean result = super.finishComposingText();
                    post(Editor.this::commit);
                    return result;
                }
            };
        }

        private boolean atPlaceholder() {
            Editable text = getText();
            return " ".contentEquals(text) && getSelectionStart() == 1
                && getSelectionEnd() == 1
                && BaseInputConnection.getComposingSpanStart(text) < 0;
        }

        private void commit() {
            Editable text = getText();
            if (BaseInputConnection.getComposingSpanStart(text) >= 0) return;
            if (" ".contentEquals(text)) return;
            if (text.length() == 0) {
                output.append('\b');
            } else {
                int start = text.charAt(0) == ' ' ? 1 : 0;
                output.append(text, start, text.length());
            }
            text.replace(0, text.length(), " ");
            setSelection(1);
        }
    }
}
