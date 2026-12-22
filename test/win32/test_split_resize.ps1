param([Parameter(Mandatory=$true)][string]$ExePath)

# Resizing panes must not lose text, misplace a divider or show the desktop.
#
# - PowerShell does not redraw its prompt after a resize, so the terminal
#   must not clear it. The shell integration says so with `redraw=0`.
# - A divider inside another split must follow the pointer. Its position
#   used to be calculated against the whole window.
# - While a divider moves, no part of the window may be left without a
#   picture: the window has no surface of its own, so the desktop shows
#   there. A magenta window directly behind makes that measurable.
#
# All messages target windows of the process this test started; no global
# input or focus APIs are used. The check for the desktop reads the screen,
# so it needs the test window to be visible.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'support.ps1')
Exit-IfSessionLocked 'split_resize'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing, System.Windows.Forms
Add-Type -ReferencedAssemblies System.Drawing, System.Windows.Forms -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;
// Shown without taking the focus and kept out of the taskbar.
public class SplitResizeBackground : Form {
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { var p = base.CreateParams; p.ExStyle |= 0x08000000 | 0x80; return p; }
    }
}
public static class SplitResizeTest {
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] struct Point { public int X, Y; }
    public static int ProcessId;
    delegate bool EnumProc(IntPtr h, IntPtr data);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc callback, IntPtr data);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc callback, IntPtr data);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder text, int count);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder text, int count);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out Rect r);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out Rect r);
    [DllImport("user32.dll")] static extern bool ScreenToClient(IntPtr h, ref Point p);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr h, ref Point p);
    [DllImport("user32.dll", SetLastError=true)] static extern bool PostMessage(IntPtr h, uint message, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    const uint SWP_NOSIZE = 1, SWP_NOMOVE = 2, SWP_NOZORDER = 4, SWP_NOACTIVATE = 0x10;
    static string Class(IntPtr h) { var name = new StringBuilder(128); GetClassName(h, name, name.Capacity); return name.ToString(); }
    public static IntPtr Check(IntPtr h) {
        uint pid;
        if (h == IntPtr.Zero || GetWindowThreadProcessId(h, out pid) == 0 || pid != ProcessId)
            throw new Exception("Refusing a window not owned by this test process");
        return h;
    }
    public static IntPtr Window() {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr data) {
            uint pid; GetWindowThreadProcessId(h, out pid);
            if (pid == ProcessId && IsWindowVisible(h) && Class(h) == "GhosttyWindow") { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
    public static IntPtr[] Panes(IntPtr window) {
        var panes = new List<IntPtr>();
        EnumChildWindows(Check(window), delegate(IntPtr h, IntPtr data) {
            if (Class(h) == "GhosttyTerminal" && IsWindowVisible(h)) panes.Add(h);
            return true;
        }, IntPtr.Zero);
        return panes.ToArray();
    }
    public static string Title(IntPtr window) {
        var text = new StringBuilder(256); GetWindowText(Check(window), text, text.Capacity);
        return text.ToString();
    }
    public static Rect Bounds(IntPtr window) { Rect r; GetWindowRect(Check(window), out r); return r; }
    public static Rect Client(IntPtr window) { Rect r; GetClientRect(Check(window), out r); return r; }
    // A pane's rectangle in the client coordinates of its window.
    public static Rect PaneRect(IntPtr window, IntPtr pane) {
        Rect r; GetWindowRect(Check(pane), out r);
        var a = new Point { X = r.Left, Y = r.Top }; var b = new Point { X = r.Right, Y = r.Bottom };
        ScreenToClient(Check(window), ref a); ScreenToClient(window, ref b);
        return new Rect { Left = a.X, Top = a.Y, Right = b.X, Bottom = b.Y };
    }
    public static void Key(IntPtr pane, int virtualKey) {
        if (Class(Check(pane)) != "GhosttyTerminal") throw new Exception("Expected a terminal pane");
        if (!PostMessage(pane, 0x100, (IntPtr)virtualKey, (IntPtr)1) ||
            !PostMessage(pane, 0x101, (IntPtr)virtualKey, unchecked((IntPtr)(long)0xC0000001)))
            throw new Exception("Could not post a key to the test pane");
    }
    public static void Mouse(IntPtr window, uint message, int keys, int x, int y) {
        if (!PostMessage(Check(window), message, (IntPtr)keys, (IntPtr)((y << 16) | (x & 0xffff))))
            throw new Exception("Could not post a mouse message to the test window");
    }
    public static void Resize(IntPtr window, int width, int height) {
        SetWindowPos(Check(window), IntPtr.Zero, 0, 0, width, height, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
    }
    // Puts the test's own background window directly behind the test window.
    public static void PlaceBehind(Form background, IntPtr window) {
        SetWindowPos(background.Handle, Check(window), 0, 0, 0, 0, SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE);
    }
    // The number of pixels of the client area that show the magenta window
    // behind it, read from the screen. Saves the picture when any do.
    public static int Uncovered(IntPtr window, string path) {
        Rect c = Client(window); var origin = new Point(); ClientToScreen(window, ref origin);
        int count = 0;
        using (var picture = new Bitmap(c.Right, c.Bottom, PixelFormat.Format32bppArgb)) {
            using (var g = Graphics.FromImage(picture)) g.CopyFromScreen(origin.X, origin.Y, 0, 0, picture.Size);
            var data = picture.LockBits(new Rectangle(0, 0, c.Right, c.Bottom), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            var row = new byte[c.Right * 4];
            for (int y = 0; y < c.Bottom; y++) {
                Marshal.Copy(data.Scan0 + y * data.Stride, row, 0, row.Length);
                for (int x = 0; x < c.Right; x++)
                    if (row[x * 4] > 200 && row[x * 4 + 1] < 60 && row[x * 4 + 2] > 200) count++;
            }
            picture.UnlockBits(data);
            if (count > 0) picture.Save(path, ImageFormat.Png);
        }
        return count;
    }
}
'@
# Coordinates in pixels, as the window's own messages use them.
[void][SplitResizeTest]::SetThreadDpiAwarenessContext([IntPtr](-4))

$ExePath = (Get-Item -LiteralPath $ExePath).FullName
$taskDir = Join-Path $env:TEMP ('ghostty-split-resize-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $taskDir | Out-Null
$proc = $null
$background = $null
$passed = $false

function Assert-True($condition, [string]$description, [string]$detail = '') {
    if (-not $condition) { throw "FAIL: $description$(if ($detail) { " ($detail)" }). Diagnostics: $taskDir" }
    Write-Output "PASS: $description"
}
function Wait-For($condition, [string]$description, $seconds = 30) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while (-not (& $condition)) {
        $proc.Refresh()
        if ($proc.HasExited) { throw "GhostWin exited while waiting for $description" }
        if ((Get-Date) -gt $deadline) { throw "Timed out: $description. Diagnostics: $taskDir" }
        Start-Sleep -Milliseconds 100
    }
}
# The text of a pane, as a screen reader gets it.
function Get-PaneText([IntPtr]$pane) {
    $element = [System.Windows.Automation.AutomationElement]::FromHandle($pane)
    $element.GetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern).DocumentRange.GetText(-1)
}
# A pane that was a few columns wide keeps its prompt on several lines, so
# line breaks do not count.
function Test-Prompt([IntPtr]$pane) { ((Get-PaneText $pane) -replace '\s', '') -match 'PS[A-Za-z]:\\.*>' }
function Get-Panes { @([SplitResizeTest]::Panes($window) | Sort-Object { ([SplitResizeTest]::PaneRect($window, $_)).Left }) }

try {
    $arguments = '--config-default-files=false --auto-update=off --confirm-close-surface=false' +
        ' --keybind=f8=new_split:right --command="powershell.exe -NoLogo -NoProfile"'
    $proc = Start-Process -FilePath $ExePath -ArgumentList $arguments -PassThru
    [SplitResizeTest]::ProcessId = $proc.Id
    Wait-For { [SplitResizeTest]::Window() -ne [IntPtr]::Zero } 'the window'
    $window = [SplitResizeTest]::Window()
    Wait-For { @([SplitResizeTest]::Panes($window)).Count -eq 1 } 'the first pane'
    $first = [SplitResizeTest]::Panes($window)[0]
    Wait-For { Test-Prompt $first } 'the PowerShell prompt'
    # The integration sets the title to the directory. Without it the prompt
    # is not marked, and the check below would pass without testing anything.
    $leaf = Split-Path -Leaf $env:USERPROFILE
    Wait-For { [SplitResizeTest]::Title($window) -ceq $leaf } "the shell integration to set the title to '$leaf'"

    $bounds = [SplitResizeTest]::Bounds($window)
    $width = $bounds.Right - $bounds.Left; $height = $bounds.Bottom - $bounds.Top
    [SplitResizeTest]::Resize($window, $width - 160, $height - 80)
    Start-Sleep -Milliseconds 1500
    Assert-True (Test-Prompt $first) 'the prompt is still there after the window was resized' (Get-PaneText $first).Trim()
    [SplitResizeTest]::Resize($window, $width, $height)

    # Two splits to the right: the second divider is inside the first split.
    [SplitResizeTest]::Key($first, 0x77)
    Wait-For { @([SplitResizeTest]::Panes($window)).Count -eq 2 } 'the second pane'
    $second = @([SplitResizeTest]::Panes($window) | Where-Object { $_ -ne $first })[0]
    Wait-For { Test-Prompt $second } 'the prompt of the second pane'
    [SplitResizeTest]::Key($second, 0x77)
    Wait-For { @([SplitResizeTest]::Panes($window)).Count -eq 3 } 'the third pane'
    $panes = Get-Panes
    Wait-For { Test-Prompt $panes[2] } 'the prompt of the third pane'
    Start-Sleep -Milliseconds 500

    $middle = [SplitResizeTest]::PaneRect($window, $panes[1]); $right = [SplitResizeTest]::PaneRect($window, $panes[2])
    $x = [int](($middle.Right + $right.Left) / 2); $y = [int](($middle.Top + $middle.Bottom) / 2)
    $target = $x - 100
    [SplitResizeTest]::Mouse($window, 0x201, 1, $x, $y)
    foreach ($step in 1..10) { [SplitResizeTest]::Mouse($window, 0x200, 1, $x - 10 * $step, $y); Start-Sleep -Milliseconds 30 }
    Start-Sleep -Milliseconds 500
    $middle = [SplitResizeTest]::PaneRect($window, $panes[1]); $right = [SplitResizeTest]::PaneRect($window, $panes[2])
    $divider = [int](($middle.Right + $right.Left) / 2)
    Assert-True ([Math]::Abs($divider - $target) -le 4) 'a divider inside another split follows the pointer' "dragged from $x to $target, it is at $divider"

    # Still dragging. Jump in both directions and read the screen at once:
    # a pane that has moved without its picture leaves the desktop visible.
    $background = New-Object SplitResizeBackground
    $background.FormBorderStyle = 'None'; $background.ShowInTaskbar = $false; $background.StartPosition = 'Manual'
    $background.BackColor = [Drawing.Color]::FromArgb(255, 0, 255)
    $background.Bounds = New-Object Drawing.Rectangle ($bounds.Left - 20), ($bounds.Top - 20), ($width + 40), ($height + 40)
    $background.Show(); $background.Refresh()
    [SplitResizeTest]::PlaceBehind($background, $window)
    Start-Sleep -Milliseconds 500
    $rest = [SplitResizeTest]::Uncovered($window, (Join-Path $taskDir 'uncovered-at-rest.png'))
    Assert-True ($rest -eq 0) 'the window covers the desktop at rest' "$rest pixels show the window behind"
    $worst = 0; $shots = 0; $position = $target
    foreach ($jump in -60, 140, -160, 120, -150, 110) {
        $position += $jump
        [SplitResizeTest]::Mouse($window, 0x200, 1, $position, $y)
        foreach ($shot in 1..3) {
            $shots++
            $uncovered = [SplitResizeTest]::Uncovered($window, (Join-Path $taskDir "uncovered-$shots.png"))
            if ($uncovered -gt $worst) { $worst = $uncovered }
        }
        Start-Sleep -Milliseconds 300
    }
    [SplitResizeTest]::Mouse($window, 0x202, 0, $position, $y)
    Assert-True ($worst -eq 0) 'the desktop never shows while a divider is dragged' "up to $worst pixels showed the window behind"

    Start-Sleep -Milliseconds 1000
    $missing = @(0..2 | Where-Object { -not (Test-Prompt $panes[$_]) })
    $detail = @($missing | ForEach-Object { "pane $_ shows '$((Get-PaneText $panes[$_]).Trim())'" }) -join '; '
    Assert-True ($missing.Count -eq 0) 'every pane keeps its prompt after its size changed' $detail
    $passed = $true
} finally {
    if ($background) { $background.Close(); $background.Dispose() }
    if ($proc -and -not $proc.HasExited) {
        & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null
        [void]$proc.WaitForExit(5000)
    }
    Complete-TestArtifacts $taskDir $passed
}
