import CryptoKit
import Foundation

/// Universal zero-dependency Windows 10 & Windows 11 Guest Agent (`shermanst-guest-agent.ps1`).
///
/// Runs on any stock Windows 10/11 machine with OpenSSH Server enabled (zero Python, WSL,
/// or third-party installs required) using built-in PowerShell 5.1 + .NET Framework 4.x
/// inline C# (`Add-Type` cached to a local DLL for instant startup). Speaks
/// `AgentVMVsockFrameCodec` v2 (`0x01`..`0x04`, `0x10`, `0x11`, and `0x20` binary `videoFrame`)
/// directly over raw Win32 stdio pipes (`GetStdHandle` + `ReadFile`/`WriteFile`).
///
/// Automatically bridges Windows OpenSSH Session 0 isolation into the logged-in user's
/// interactive desktop (Session 1) via a current-user Interactive Scheduled Task XML
/// (`InteractiveToken`) over an authenticated `127.0.0.1` loopback channel, auto-probes
/// GPU/ffmpeg `ddagrab` vs built-in C# GDI+ capture, and injects sub-1ms Win32 `SendInput`.
enum WindowsGuestAgentScript {
    static let fileName = "shermanst-guest-agent.ps1"

    static let agentSHA256: String = {
        let digest = SHA256.hash(data: Data(scriptSource.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }()

    static let scriptSource: String = #"""
param(
    [switch]$Stdio,
    [string]$Root = "~/shermanst-workspace",
    [switch]$GuiWorker,
    [int]$BridgePort = 0,
    [string]$BridgeToken = ""
)

$ErrorActionPreference = "Stop"

$CSharpSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;

namespace ShermanStWinAgent
{
    public static class NativeWin32
    {
        public const int STD_INPUT_HANDLE = -10;
        public const int STD_OUTPUT_HANDLE = -11;
        public const int INPUT_MOUSE = 0;
        public const int INPUT_KEYBOARD = 1;
        public const uint MOUSEEVENTF_MOVE = 0x0001;
        public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
        public const uint MOUSEEVENTF_LEFTUP = 0x0004;
        public const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
        public const uint MOUSEEVENTF_RIGHTUP = 0x0010;
        public const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
        public const uint MOUSEEVENTF_MIDDLEUP = 0x0040;
        public const uint MOUSEEVENTF_WHEEL = 0x0800;
        public const uint MOUSEEVENTF_HWHEEL = 0x1000;
        public const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;
        public const uint MOUSEEVENTF_ABSOLUTE = 0x8000;
        public const uint KEYEVENTF_KEYUP = 0x0002;
        public const uint KEYEVENTF_UNICODE = 0x0004;
        public const int SM_XVIRTUALSCREEN = 76;
        public const int SM_YVIRTUALSCREEN = 77;
        public const int SM_CXVIRTUALSCREEN = 78;
        public const int SM_CYVIRTUALSCREEN = 79;

        [StructLayout(LayoutKind.Sequential)]
        public struct INPUT
        {
            public int type;
            public InputUnion U;
        }

        [StructLayout(LayoutKind.Explicit)]
        public struct InputUnion
        {
            [FieldOffset(0)] public MOUSEINPUT mi;
            [FieldOffset(0)] public KEYBDINPUT ki;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct MOUSEINPUT
        {
            public int dx;
            public int dy;
            public uint mouseData;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct KEYBDINPUT
        {
            public ushort wVk;
            public ushort wScan;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
        public struct MEMORYSTATUSEX
        {
            public uint dwLength;
            public uint dwMemoryLoad;
            public ulong ullTotalPhys;
            public ulong ullAvailPhys;
            public ulong ullTotalPageFile;
            public ulong ullAvailPageFile;
            public ulong ullTotalVirtual;
            public ulong ullAvailVirtual;
            public ulong ullAvailExtendedVirtual;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern IntPtr GetStdHandle(int nStdHandle);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool ReadFile(IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToRead, out uint lpNumberOfBytesRead, IntPtr lpOverlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool WriteFile(IntPtr hFile, byte[] lpBuffer, uint nNumberOfBytesToWrite, out uint lpNumberOfBytesWritten, IntPtr lpOverlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

        [DllImport("user32.dll")]
        public static extern int GetSystemMetrics(int nIndex);

        [DllImport("user32.dll")]
        public static extern bool SetProcessDPIAware();

        public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")]
        public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll")]
        public static extern bool EnumChildWindows(IntPtr hWndParent, EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        public static extern int GetWindowTextW(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        public static extern int GetClassNameW(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

        [DllImport("user32.dll")]
        public static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("user32.dll")]
        public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

        [DllImport("user32.dll")]
        public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

        [DllImport("user32.dll")]
        public static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        public static extern bool MoveWindow(IntPtr hWnd, int X, int Y, int nWidth, int nHeight, bool bRepaint);

        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();

        [StructLayout(LayoutKind.Sequential)]
        public struct RECT
        {
            public int Left, Top, Right, Bottom;
        }

        public static List<Dictionary<string, object>> ListWindows(string appFilter, bool includeMinimized)
        {
            var list = new List<Dictionary<string, object>>();
            EnumWindows((hWnd, lParam) =>
            {
                if (!IsWindowVisible(hWnd)) return true;
                if (!includeMinimized && IsIconic(hWnd)) return true;
                var sb = new StringBuilder(512);
                GetWindowTextW(hWnd, sb, sb.Capacity);
                string title = sb.ToString().Trim();
                if (string.IsNullOrEmpty(title)) return true;
                uint pid;
                GetWindowThreadProcessId(hWnd, out pid);
                string procName = "";
                try { procName = Process.GetProcessById((int)pid).ProcessName; } catch { }
                if (!string.IsNullOrEmpty(appFilter) &&
                    procName.IndexOf(appFilter, StringComparison.OrdinalIgnoreCase) < 0 &&
                    title.IndexOf(appFilter, StringComparison.OrdinalIgnoreCase) < 0)
                {
                    return true;
                }
                RECT r;
                GetWindowRect(hWnd, out r);
                list.Add(new Dictionary<string, object>
                {
                    { "window_id", hWnd.ToInt64() },
                    { "pid", (int)pid },
                    { "title", title },
                    { "app_name", procName },
                    { "app_bundle_id", procName },
                    { "bounds", new Dictionary<string, object> { { "x", r.Left }, { "y", r.Top }, { "width", Math.Max(0, r.Right - r.Left) }, { "height", Math.Max(0, r.Bottom - r.Top) } } }
                });
                return list.Count < 80;
            }, IntPtr.Zero);
            return list;
        }

        public static List<Dictionary<string, object>> InspectForegroundControls(int maxElements)
        {
            var elements = new List<Dictionary<string, object>>();
            IntPtr fg = GetForegroundWindow();
            if (fg == IntPtr.Zero) return elements;
            EnumChildWindows(fg, (hChild, lParam) =>
            {
                if (!IsWindowVisible(hChild)) return true;
                var clsSb = new StringBuilder(128);
                GetClassNameW(hChild, clsSb, clsSb.Capacity);
                string cls = clsSb.ToString();
                var txtSb = new StringBuilder(256);
                GetWindowTextW(hChild, txtSb, txtSb.Capacity);
                int style = GetWindowLong(hChild, -16);
                bool isPassword = (cls.IndexOf("edit", StringComparison.OrdinalIgnoreCase) >= 0) && ((style & 0x0020) != 0);
                string safeText = isPassword ? "<redacted>" : txtSb.ToString();
                RECT r;
                GetWindowRect(hChild, out r);
                elements.Add(new Dictionary<string, object>
                {
                    { "element_id", "win-" + hChild.ToInt64() },
                    { "role", cls },
                    { "title", safeText },
                    { "label", safeText },
                    { "enabled", true },
                    { "bounds", new Dictionary<string, object> { { "x", r.Left }, { "y", r.Top }, { "width", Math.Max(0, r.Right - r.Left) }, { "height", Math.Max(0, r.Bottom - r.Top) } } }
                });
                return elements.Count < maxElements;
            }, IntPtr.Zero);
            return elements;
        }

        public static Rectangle GetPrimaryBounds()
        {
            try { SetProcessDPIAware(); } catch { }
            var b = Screen.PrimaryScreen != null ? Screen.PrimaryScreen.Bounds : new Rectangle(0, 0, 1920, 1080);
            if (b.Width <= 0 || b.Height <= 0) return new Rectangle(0, 0, 1920, 1080);
            return b;
        }

        private static void ToAbsolute(int x, int y, out int ax, out int ay)
        {
            int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
            int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
            int vw = Math.Max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
            int vh = Math.Max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));
            ax = (int)Math.Round(((x - vx) * 65535.0) / Math.Max(1, vw - 1));
            ay = (int)Math.Round(((y - vy) * 65535.0) / Math.Max(1, vh - 1));
            ax = Math.Max(0, Math.Min(65535, ax));
            ay = Math.Max(0, Math.Min(65535, ay));
        }

        private static void SendMouse(int x, int y, uint flags, uint data = 0)
        {
            int ax, ay;
            ToAbsolute(x, y, out ax, out ay);
            var inp = new INPUT[1];
            inp[0].type = INPUT_MOUSE;
            inp[0].U.mi.dx = ax;
            inp[0].U.mi.dy = ay;
            inp[0].U.mi.mouseData = data;
            inp[0].U.mi.dwFlags = flags | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
            SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
        }

        public static void Click(int x, int y, string button)
        {
            uint down = MOUSEEVENTF_LEFTDOWN, up = MOUSEEVENTF_LEFTUP;
            if (button == "right") { down = MOUSEEVENTF_RIGHTDOWN; up = MOUSEEVENTF_RIGHTUP; }
            else if (button == "middle") { down = MOUSEEVENTF_MIDDLEDOWN; up = MOUSEEVENTF_MIDDLEUP; }
            int reps = button == "triple" ? 3 : (button == "double" ? 2 : 1);
            SendMouse(x, y, MOUSEEVENTF_MOVE);
            for (int i = 0; i < reps; i++)
            {
                SendMouse(x, y, MOUSEEVENTF_MOVE | down);
                SendMouse(x, y, MOUSEEVENTF_MOVE | up);
                if (i + 1 < reps) Thread.Sleep(45);
            }
        }

        public static void Move(int x, int y, int dwellMs)
        {
            SendMouse(x, y, MOUSEEVENTF_MOVE);
            if (dwellMs > 0) Thread.Sleep(Math.Min(dwellMs, 3000));
        }

        public static void Drag(int sx, int sy, int ex, int ey, string button)
        {
            uint down = MOUSEEVENTF_LEFTDOWN, up = MOUSEEVENTF_LEFTUP;
            if (button == "right") { down = MOUSEEVENTF_RIGHTDOWN; up = MOUSEEVENTF_RIGHTUP; }
            else if (button == "middle") { down = MOUSEEVENTF_MIDDLEDOWN; up = MOUSEEVENTF_MIDDLEUP; }
            SendMouse(sx, sy, MOUSEEVENTF_MOVE);
            Thread.Sleep(15);
            SendMouse(sx, sy, MOUSEEVENTF_MOVE | down);
            Thread.Sleep(25);
            int steps = 10;
            for (int s = 1; s <= steps; s++)
            {
                int mx = (int)Math.Round(sx + (ex - sx) * (s / (double)steps));
                int my = (int)Math.Round(sy + (ey - sy) * (s / (double)steps));
                SendMouse(mx, my, MOUSEEVENTF_MOVE);
                Thread.Sleep(10);
            }
            SendMouse(ex, ey, MOUSEEVENTF_MOVE | up);
        }

        public static void Scroll(int x, int y, int dx, int dy)
        {
            SendMouse(x, y, MOUSEEVENTF_MOVE);
            if (dy != 0) SendMouse(x, y, MOUSEEVENTF_WHEEL, (uint)(dy * 120));
            if (dx != 0) SendMouse(x, y, MOUSEEVENTF_HWHEEL, (uint)(dx * 120));
        }

        private static void SendVk(ushort vk, bool keyUp)
        {
            var inp = new INPUT[1];
            inp[0].type = INPUT_KEYBOARD;
            inp[0].U.ki.wVk = vk;
            inp[0].U.ki.dwFlags = keyUp ? KEYEVENTF_KEYUP : 0;
            SendInput(1, inp, Marshal.SizeOf(typeof(INPUT)));
        }

        public static void TypeText(string text, bool pressEnter)
        {
            foreach (char ch in text)
            {
                if (ch == '\n') { SendVk(0x0D, false); SendVk(0x0D, true); continue; }
                if (ch == '\r') continue;
                if (ch == '\t') { SendVk(0x09, false); SendVk(0x09, true); continue; }
                var inp = new INPUT[2];
                inp[0].type = INPUT_KEYBOARD;
                inp[0].U.ki.wScan = (ushort)ch;
                inp[0].U.ki.dwFlags = KEYEVENTF_UNICODE;
                inp[1].type = INPUT_KEYBOARD;
                inp[1].U.ki.wScan = (ushort)ch;
                inp[1].U.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
                SendInput(2, inp, Marshal.SizeOf(typeof(INPUT)));
            }
            if (pressEnter) { SendVk(0x0D, false); SendVk(0x0D, true); }
        }

        private static ushort MapKey(string key)
        {
            string k = (key ?? "").Trim().ToLowerInvariant();
            switch (k)
            {
                case "ctrl": case "control": case "control_l": return 0x11;
                case "alt": case "option": case "alt_l": return 0x12;
                case "shift": case "shift_l": return 0x10;
                case "cmd": case "command": case "super": case "meta": case "win": case "super_l": return 0x5B;
                case "enter": case "return": return 0x0D;
                case "esc": case "escape": return 0x1B;
                case "tab": return 0x09;
                case "backspace": return 0x08;
                case "delete": case "del": return 0x2E;
                case "space": case " ": return 0x20;
                case "left": case "arrowleft": case "leftarrow": return 0x25;
                case "up": case "arrowup": case "uparrow": return 0x26;
                case "right": case "arrowright": case "rightarrow": return 0x27;
                case "down": case "arrowdown": case "downarrow": return 0x28;
                case "home": return 0x24;
                case "end": return 0x23;
                case "pageup": case "prior": return 0x21;
                case "pagedown": case "next": return 0x22;
                case "f1": return 0x70; case "f2": return 0x71; case "f3": return 0x72; case "f4": return 0x73;
                case "f5": return 0x74; case "f6": return 0x75; case "f7": return 0x76; case "f8": return 0x77;
                case "f9": return 0x78; case "f10": return 0x79; case "f11": return 0x7A; case "f12": return 0x7B;
            }
            if (k.Length == 1)
            {
                char c = char.ToUpperInvariant(k[0]);
                if ((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) return (ushort)c;
            }
            return 0;
        }

        public static bool Hotkey(List<string> keys)
        {
            var vks = new List<ushort>();
            foreach (var k in keys)
            {
                ushort vk = MapKey(k);
                if (vk == 0) return false;
                vks.Add(vk);
            }
            foreach (var vk in vks) SendVk(vk, false);
            for (int i = vks.Count - 1; i >= 0; i--) SendVk(vks[i], true);
            return true;
        }
    }

    public sealed class RawWin32PipeStream : Stream
    {
        private readonly IntPtr _handle;
        private readonly bool _canRead;
        private readonly bool _canWrite;

        public RawWin32PipeStream(IntPtr handle, bool canRead, bool canWrite)
        {
            _handle = handle;
            _canRead = canRead;
            _canWrite = canWrite;
        }

        public override bool CanRead { get { return _canRead; } }
        public override bool CanSeek { get { return false; } }
        public override bool CanWrite { get { return _canWrite; } }
        public override long Length { get { throw new NotSupportedException(); } }
        public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
        public override void Flush() { }
        public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
        public override void SetLength(long value) { throw new NotSupportedException(); }

        public override int Read(byte[] buffer, int offset, int count)
        {
            if (count <= 0) return 0;
            byte[] tmp = (offset == 0) ? buffer : new byte[count];
            uint read;
            bool ok = NativeWin32.ReadFile(_handle, tmp, (uint)count, out read, IntPtr.Zero);
            if (!ok || read == 0) return 0;
            if (offset != 0) Buffer.BlockCopy(tmp, 0, buffer, offset, (int)read);
            return (int)read;
        }

        public override void Write(byte[] buffer, int offset, int count)
        {
            int pos = 0;
            while (pos < count)
            {
                int rem = count - pos;
                byte[] chunk;
                if (offset + pos == 0 && rem == buffer.Length)
                {
                    chunk = buffer;
                }
                else
                {
                    chunk = new byte[rem];
                    Buffer.BlockCopy(buffer, offset + pos, chunk, 0, rem);
                }
                uint written;
                bool ok = NativeWin32.WriteFile(_handle, chunk, (uint)rem, out written, IntPtr.Zero);
                if (!ok || written == 0) throw new IOException("WriteFile failed on Win32 pipe.");
                pos += (int)written;
            }
        }
    }

    public static class ScreenGrabber
    {
        private static readonly ImageCodecInfo JpegCodec = GetJpegCodec();

        private static ImageCodecInfo GetJpegCodec()
        {
            foreach (var c in ImageCodecInfo.GetImageEncoders())
            {
                if (c.MimeType == "image/jpeg") return c;
            }
            return null;
        }

        public static byte[] CaptureJpeg(int maxWidth, long quality, out int logicalW, out int logicalH)
        {
            int imgW, imgH;
            return CaptureJpeg(maxWidth, quality, out logicalW, out logicalH, out imgW, out imgH);
        }

        public static byte[] CaptureJpeg(int maxWidth, long quality, out int logicalW, out int logicalH, out int imageW, out int imageH)
        {
            var bounds = NativeWin32.GetPrimaryBounds();
            logicalW = bounds.Width;
            logicalH = bounds.Height;
            imageW = bounds.Width;
            imageH = bounds.Height;
            int cappedMaxW = Math.Max(320, Math.Min(3840, maxWidth > 0 ? maxWidth : 1280));
            using (var raw = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format24bppRgb))
            {
                using (var g = Graphics.FromImage(raw))
                {
                    g.CopyFromScreen(bounds.X, bounds.Y, 0, 0, bounds.Size, CopyPixelOperation.SourceCopy);
                }
                int targetW = (bounds.Width > cappedMaxW) ? cappedMaxW : bounds.Width;
                long[] qualities = new long[] { quality, 58, 42 };
                int[] widthSteps = new int[] { targetW, Math.Max(320, (int)Math.Round(targetW * 0.72)), Math.Max(320, (int)Math.Round(targetW * 0.5)) };
                byte[] best = null;
                for (int wIdx = 0; wIdx < widthSteps.Length; wIdx++)
                {
                    int tw = widthSteps[wIdx];
                    int th = (tw >= bounds.Width)
                        ? bounds.Height
                        : Math.Max(2, (int)Math.Round(bounds.Height * (tw / (double)bounds.Width)) & ~1);
                    Bitmap toEncode = raw;
                    Bitmap scaled = null;
                    try
                    {
                        if (tw < bounds.Width)
                        {
                            scaled = new Bitmap(tw, th, PixelFormat.Format24bppRgb);
                            using (var gs = Graphics.FromImage(scaled))
                            {
                                gs.InterpolationMode = InterpolationMode.Bilinear;
                                gs.CompositingQuality = CompositingQuality.HighSpeed;
                                gs.DrawImage(raw, 0, 0, tw, th);
                            }
                            toEncode = scaled;
                        }
                        for (int qIdx = 0; qIdx < qualities.Length; qIdx++)
                        {
                            long qVal = qualities[qIdx];
                            using (var ms = new MemoryStream())
                            {
                                if (JpegCodec != null)
                                {
                                    using (var ep = new EncoderParameters(1))
                                    {
                                        ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, qVal);
                                        toEncode.Save(ms, JpegCodec, ep);
                                    }
                                }
                                else
                                {
                                    toEncode.Save(ms, ImageFormat.Jpeg);
                                }
                                best = ms.ToArray();
                                imageW = tw;
                                imageH = th;
                                if (best.Length <= 700000) return best;
                            }
                            if (wIdx == 0 && qIdx == 0 && best != null && best.Length <= 700000) return best;
                        }
                    }
                    finally
                    {
                        if (scaled != null) scaled.Dispose();
                    }
                }
                return best != null ? best : new byte[0];
            }
        }
    }

    public class FrameTransport
    {
        public const byte KIND_RPC_REQUEST = 0x01;
        public const byte KIND_RPC_RESPONSE = 0x02;
        public const byte KIND_RPC_EVENT = 0x03;
        public const byte KIND_RPC_CANCEL = 0x04;
        public const byte KIND_FILE_CHUNK = 0x10;
        public const byte KIND_FILE_ACK = 0x11;
        public const byte KIND_VIDEO_FRAME = 0x20;
        public const int MAX_PAYLOAD = 8388608;

        private readonly Stream _inStream;
        private readonly Stream _outStream;
        private readonly object _writeLock = new object();

        public FrameTransport(Stream inStream, Stream outStream)
        {
            _inStream = inStream;
            _outStream = outStream;
        }

        private byte[] ReadExact(int count)
        {
            byte[] buf = new byte[count];
            int off = 0;
            while (off < count)
            {
                int n = _inStream.Read(buf, off, count - off);
                if (n <= 0) return null;
                off += n;
            }
            return buf;
        }

        public bool RecvFrame(out byte kind, out uint streamId, out byte[] payload)
        {
            kind = 0; streamId = 0; payload = null;
            byte[] hdr = ReadExact(4);
            if (hdr == null) return false;
            int len = (hdr[0] << 24) | (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
            if (len <= 0 || len > MAX_PAYLOAD + 5) return false;
            byte[] body = ReadExact(len);
            if (body == null) return false;
            if (body[0] == 0x7B)
            {
                kind = KIND_RPC_REQUEST;
                streamId = 0;
                payload = body;
                return true;
            }
            if (body.Length < 5) return false;
            kind = body[0];
            streamId = (uint)((body[1] << 24) | (body[2] << 16) | (body[3] << 8) | body[4]);
            payload = new byte[body.Length - 5];
            Buffer.BlockCopy(body, 5, payload, 0, payload.Length);
            return true;
        }

        public bool SendRaw(byte kind, uint streamId, byte[] payload)
        {
            if (payload == null || payload.Length > MAX_PAYLOAD) return false;
            int bodyLen = 5 + payload.Length;
            byte[] frame = new byte[4 + bodyLen];
            frame[0] = (byte)((bodyLen >> 24) & 0xFF);
            frame[1] = (byte)((bodyLen >> 16) & 0xFF);
            frame[2] = (byte)((bodyLen >> 8) & 0xFF);
            frame[3] = (byte)(bodyLen & 0xFF);
            frame[4] = kind;
            frame[5] = (byte)((streamId >> 24) & 0xFF);
            frame[6] = (byte)((streamId >> 16) & 0xFF);
            frame[7] = (byte)((streamId >> 8) & 0xFF);
            frame[8] = (byte)(streamId & 0xFF);
            Buffer.BlockCopy(payload, 0, frame, 9, payload.Length);
            try
            {
                lock (_writeLock)
                {
                    _outStream.Write(frame, 0, frame.Length);
                    _outStream.Flush();
                }
                return true;
            }
            catch { return false; }
        }

        public bool SendJson(byte kind, object obj, uint streamId = 0)
        {
            var serializer = new JavaScriptSerializer { MaxJsonLength = 8 * 1024 * 1024 };
            byte[] raw = Encoding.UTF8.GetBytes(serializer.Serialize(obj));
            return SendRaw(kind, streamId, raw);
        }

        public Dictionary<string, object> DecodeJson(byte[] payload)
        {
            try
            {
                var serializer = new JavaScriptSerializer { MaxJsonLength = 8 * 1024 * 1024 };
                return serializer.Deserialize<Dictionary<string, object>>(Encoding.UTF8.GetString(payload));
            }
            catch { return null; }
        }
    }

    public class WinAgentHost
    {
        private readonly FrameTransport _transport;
        private readonly string _pinnedRoot;
        private readonly string _scriptPath;
        private readonly string _agentSha;
        private string _cwd;
        private readonly object _lock = new object();
        private readonly object _workerStartLock = new object();
        private readonly Dictionary<string, Process> _activeProcs = new Dictionary<string, Process>();
        private readonly Dictionary<uint, UploadState> _uploads = new Dictionary<uint, UploadState>();
        private FrameTransport _workerTransport;
        private TcpListener _workerListener;
        private string _bridgeToken;
        private int _bridgePort;
        private string _lastWorkerError = "";
        private readonly Dictionary<string, ManualResetEventSlim> _workerWaiters = new Dictionary<string, ManualResetEventSlim>();
        private readonly Dictionary<string, Dictionary<string, object>> _workerReplies = new Dictionary<string, Dictionary<string, object>>();
        private int _logicalW = 1920;
        private int _logicalH = 1080;
        private string _captureBackend = "windows_gdi";
        private string _gpuName = "";
        private bool _hasFfmpegDda = false;
        private volatile bool _workerConnected = false;

        private class UploadState
        {
            public string TransferId;
            public string FinalPath;
            public string TempPath;
            public FileStream Stream;
            public long ExpectedSize;
            public long Received;
            public string ExpectedSha;
            public SHA256 Hasher;
        }

        public WinAgentHost(string pinnedRoot, string scriptPath, string agentSha)
        {
            IntPtr hIn = NativeWin32.GetStdHandle(NativeWin32.STD_INPUT_HANDLE);
            IntPtr hOut = NativeWin32.GetStdHandle(NativeWin32.STD_OUTPUT_HANDLE);
            _transport = new FrameTransport(
                new RawWin32PipeStream(hIn, true, false),
                new RawWin32PipeStream(hOut, false, true)
            );
            _pinnedRoot = Path.GetFullPath(ExpandTilde(pinnedRoot));
            Directory.CreateDirectory(_pinnedRoot);
            _cwd = _pinnedRoot;
            _scriptPath = scriptPath;
            _agentSha = agentSha;
            ProbeHostCapabilities();
        }

        private static string ExpandTilde(string p)
        {
            if (string.IsNullOrWhiteSpace(p) || p == "~") return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            if (p.StartsWith("~/") || p.StartsWith("~\\"))
                return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), p.Substring(2));
            return p;
        }

        private string ResolvePinnedPath(string rel)
        {
            if (rel != null && rel.IndexOf('\0') >= 0)
            {
                throw new ArgumentException("INVALID_ARGUMENT: Path contains null byte.");
            }
            string r = string.IsNullOrWhiteSpace(rel) ? "." : rel.Replace('/', '\\');
            if (Path.IsPathRooted(r))
            {
                throw new UnauthorizedAccessException("PATH_TRAVERSAL_BLOCKED: Absolute paths are forbidden inside pinned root.");
            }
            string combined = Path.GetFullPath(Path.Combine(_pinnedRoot, r));
            string rootNorm = _pinnedRoot.TrimEnd('\\') + "\\";
            if (!combined.Equals(_pinnedRoot.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase) &&
                !combined.StartsWith(rootNorm, StringComparison.OrdinalIgnoreCase))
            {
                throw new UnauthorizedAccessException("PATH_TRAVERSAL_BLOCKED: Path escapes pinned workspace root.");
            }
            // Reject reparse points / symlinks anywhere inside the relative path.
            string cur = _pinnedRoot.TrimEnd('\\');
            foreach (string part in r.Split(new[] { '\\' }, StringSplitOptions.RemoveEmptyEntries))
            {
                if (part == ".") continue;
                if (part == "..") throw new UnauthorizedAccessException("PATH_TRAVERSAL_BLOCKED: Invalid '..' segment.");
                cur = Path.Combine(cur, part);
                if (File.Exists(cur) || Directory.Exists(cur))
                {
                    var attrs = File.GetAttributes(cur);
                    if ((attrs & FileAttributes.ReparsePoint) != 0)
                    {
                        throw new UnauthorizedAccessException("SYMLINK_BLOCKED: Symbolic link / reparse point rejected at '" + part + "'.");
                    }
                }
            }
            return combined;
        }

        private static string RunSubprocessCapture(string exe, string args, int timeoutMs, out int exitCode)
        {
            exitCode = -1;
            try
            {
                var p = new Process();
                p.StartInfo.FileName = exe;
                p.StartInfo.Arguments = args;
                p.StartInfo.UseShellExecute = false;
                p.StartInfo.CreateNoWindow = true;
                p.StartInfo.RedirectStandardInput = true;
                p.StartInfo.RedirectStandardOutput = true;
                p.StartInfo.RedirectStandardError = true;
                p.Start();
                try { p.StandardInput.Close(); } catch { }
                string stdout = p.StandardOutput.ReadToEnd();
                string stderr = p.StandardError.ReadToEnd();
                if (!p.WaitForExit(timeoutMs))
                {
                    try { p.Kill(); } catch { }
                    return "timeout";
                }
                exitCode = p.ExitCode;
                return (stdout + " " + stderr).Trim();
            }
            catch (Exception ex)
            {
                return ex.Message;
            }
        }

        private void ProbeHostCapabilities()
        {
            int ec;
            string ffOut = RunSubprocessCapture("ffmpeg", "-hide_banner -filters", 3000, out ec);
            if (ec == 0 && ffOut.IndexOf("ddagrab", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                _hasFfmpegDda = true;
                _captureBackend = "windows_dxgi";
            }

            string gpuOut = RunSubprocessCapture(
                "powershell.exe",
                "-NoLogo -NoProfile -NonInteractive -InputFormat None -Command \"(Get-CimInstance Win32_VideoController | Select-Object -First 1 -ExpandProperty Name)\"",
                3000,
                out ec
            );
            if (ec == 0 && !string.IsNullOrWhiteSpace(gpuOut))
            {
                _gpuName = gpuOut.Trim();
            }
        }

        private void EnsureInteractiveWorker()
        {
            lock (_workerStartLock)
            {
                if (_workerConnected) return;
                int curSession = Process.GetCurrentProcess().SessionId;
                if (curSession != 0)
                {
                    _workerConnected = true;
                    var b = NativeWin32.GetPrimaryBounds();
                    _logicalW = b.Width;
                    _logicalH = b.Height;
                    return;
                }
                try
                {
                    if (_workerListener == null)
                    {
                        byte[] tokBytes = new byte[16];
                        using (var rng = RandomNumberGenerator.Create()) rng.GetBytes(tokBytes);
                        _bridgeToken = BitConverter.ToString(tokBytes).Replace("-", "").ToLowerInvariant();
                        _workerListener = new TcpListener(IPAddress.Loopback, 0);
                        _workerListener.Start();
                        _bridgePort = ((IPEndPoint)_workerListener.LocalEndpoint).Port;
                        var acceptThread = new Thread(AcceptWorkerLoop) { IsBackground = true };
                        acceptThread.Start();
                    }

                    string taskName = "ShermanStInteractiveWorker";
                    string userId = WindowsIdentity.GetCurrent().Name;
                    string workerArgs = "-NoLogo -NoProfile -NonInteractive -InputFormat None -WindowStyle Hidden -ExecutionPolicy Bypass -File \""
                        + _scriptPath + "\" -GuiWorker -BridgePort " + _bridgePort + " -BridgeToken " + _bridgeToken;
                    string xml = "<?xml version=\"1.0\" encoding=\"UTF-16\"?>\r\n"
                        + "<Task version=\"1.2\" xmlns=\"http://schemas.microsoft.com/windows/2004/02/mit/task\">\r\n"
                        + "  <Principals>\r\n"
                        + "    <Principal id=\"Author\">\r\n"
                        + "      <UserId>" + SecurityElement.Escape(userId) + "</UserId>\r\n"
                        + "      <LogonType>InteractiveToken</LogonType>\r\n"
                        + "      <RunLevel>LeastPrivilege</RunLevel>\r\n"
                        + "    </Principal>\r\n"
                        + "  </Principals>\r\n"
                        + "  <Settings>\r\n"
                        + "    <MultipleInstancesPolicy>StopExisting</MultipleInstancesPolicy>\r\n"
                        + "    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>\r\n"
                        + "    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>\r\n"
                        + "    <AllowHardTerminate>true</AllowHardTerminate>\r\n"
                        + "    <StartWhenAvailable>false</StartWhenAvailable>\r\n"
                        + "    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>\r\n"
                        + "    <AllowStartOnDemand>true</AllowStartOnDemand>\r\n"
                        + "    <Enabled>true</Enabled>\r\n"
                        + "    <Hidden>true</Hidden>\r\n"
                        + "    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>\r\n"
                        + "  </Settings>\r\n"
                        + "  <Actions Context=\"Author\">\r\n"
                        + "    <Exec>\r\n"
                        + "      <Command>powershell.exe</Command>\r\n"
                        + "      <Arguments>" + SecurityElement.Escape(workerArgs) + "</Arguments>\r\n"
                        + "    </Exec>\r\n"
                        + "  </Actions>\r\n"
                        + "</Task>\r\n";

                    string xmlPath = Path.Combine(Path.GetDirectoryName(_scriptPath), "shermanst-worker-task.xml");
                    File.WriteAllText(xmlPath, xml, Encoding.Unicode);

                    int ecCreate;
                    string createOut = RunSubprocessCapture("schtasks.exe", "/Create /F /TN \"" + taskName + "\" /XML \"" + xmlPath + "\"", 6000, out ecCreate);
                    if (ecCreate != 0)
                    {
                        _lastWorkerError = "schtasks /Create failed (" + ecCreate + "): " + createOut;
                        return;
                    }
                    int ecRun;
                    string runOut = RunSubprocessCapture("schtasks.exe", "/Run /TN \"" + taskName + "\"", 6000, out ecRun);
                    if (ecRun != 0)
                    {
                        _lastWorkerError = "schtasks /Run failed (" + ecRun + "): " + runOut;
                        return;
                    }

                    var deadline = DateTime.UtcNow.AddSeconds(7.5);
                    while (!_workerConnected && DateTime.UtcNow < deadline) Thread.Sleep(100);
                    if (!_workerConnected)
                    {
                        _lastWorkerError = "Interactive worker task started but did not connect back within 7.5s (no signed-in Windows desktop session or task blocked).";
                    }
                    else
                    {
                        _lastWorkerError = "";
                    }
                }
                catch (Exception ex)
                {
                    _lastWorkerError = ex.Message;
                }
            }
        }

        private void AcceptWorkerLoop()
        {
            try
            {
                while (true)
                {
                    var client = _workerListener.AcceptTcpClient();
                    client.NoDelay = true;
                    var stream = client.GetStream();
                    var ft = new FrameTransport(stream, stream);
                    byte kind; uint sid; byte[] payload;
                    if (!ft.RecvFrame(out kind, out sid, out payload) || kind != FrameTransport.KIND_RPC_EVENT)
                    {
                        client.Close();
                        continue;
                    }
                    var hello = ft.DecodeJson(payload);
                    if (hello == null || !hello.ContainsKey("token") || (hello["token"] as string) != _bridgeToken)
                    {
                        client.Close();
                        continue;
                    }
                    lock (_lock)
                    {
                        _workerTransport = ft;
                        _workerConnected = true;
                        if (hello.ContainsKey("logical_width")) _logicalW = Convert.ToInt32(hello["logical_width"]);
                        if (hello.ContainsKey("logical_height")) _logicalH = Convert.ToInt32(hello["logical_height"]);
                        if (hello.ContainsKey("display_backend")) _captureBackend = hello["display_backend"] as string ?? _captureBackend;
                    }
                    while (ft.RecvFrame(out kind, out sid, out payload))
                    {
                        if (kind == FrameTransport.KIND_VIDEO_FRAME)
                        {
                            _transport.SendRaw(FrameTransport.KIND_VIDEO_FRAME, 0, payload);
                        }
                        else if (kind == FrameTransport.KIND_RPC_RESPONSE)
                        {
                            var resp = ft.DecodeJson(payload);
                            if (resp != null && resp.ContainsKey("id"))
                            {
                                string rid = resp["id"] as string ?? "";
                                ManualResetEventSlim ev = null;
                                lock (_lock)
                                {
                                    _workerReplies[rid] = resp;
                                    _workerWaiters.TryGetValue(rid, out ev);
                                }
                                if (ev != null) ev.Set();
                            }
                        }
                    }
                    lock (_lock)
                    {
                        if (_workerTransport == ft) { _workerTransport = null; _workerConnected = false; }
                    }
                    client.Close();
                }
            }
            catch { }
        }

        private Dictionary<string, object> ForwardToWorker(string reqId, string method, Dictionary<string, object> args, int timeoutMs = 12000)
        {
            FrameTransport wt;
            lock (_lock) wt = _workerTransport;
            if (wt == null)
            {
                return MakeResult(reqId, false, null, "DISPLAY_LOCKED: No interactive Windows desktop session is currently logged in.");
            }
            var ev = new ManualResetEventSlim(false);
            lock (_lock) _workerWaiters[reqId] = ev;
            try
            {
                var req = new Dictionary<string, object> { { "id", reqId }, { "method", method }, { "arguments", args ?? new Dictionary<string, object>() } };
                if (!wt.SendJson(FrameTransport.KIND_RPC_REQUEST, req, 0))
                    return MakeResult(reqId, false, null, "Lost connection to Windows interactive desktop worker.");
                if (!ev.Wait(timeoutMs))
                    return MakeResult(reqId, false, null, "Timed out waiting for Windows interactive desktop worker.");
                lock (_lock)
                {
                    Dictionary<string, object> rep;
                    if (_workerReplies.TryGetValue(reqId, out rep))
                    {
                        _workerReplies.Remove(reqId);
                        return rep;
                    }
                }
                return MakeResult(reqId, false, null, "Empty worker response.");
            }
            finally
            {
                lock (_lock) { _workerWaiters.Remove(reqId); _workerReplies.Remove(reqId); }
                ev.Dispose();
            }
        }

        private static string GetPrimaryMacAddress()
        {
            try
            {
                string fallback = "";
                foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (ni.NetworkInterfaceType == NetworkInterfaceType.Loopback ||
                        ni.NetworkInterfaceType == NetworkInterfaceType.Tunnel)
                        continue;
                    var bytes = ni.GetPhysicalAddress().GetAddressBytes();
                    if (bytes == null || bytes.Length != 6)
                        continue;
                    bool allZero = true;
                    for (int i = 0; i < 6; i++)
                    {
                        if (bytes[i] != 0) { allZero = false; break; }
                    }
                    if (allZero) continue;
                    string mac = string.Format("{0:X2}:{1:X2}:{2:X2}:{3:X2}:{4:X2}:{5:X2}",
                        bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5]);
                    if (ni.OperationalStatus == OperationalStatus.Up)
                        return mac;
                    if (string.IsNullOrEmpty(fallback))
                        fallback = mac;
                }
                return fallback;
            }
            catch
            {
                return "";
            }
        }

        private Dictionary<string, object> BuildHelloMetadata()
        {
            bool guiReady = _workerConnected;
            string backend = guiReady ? _captureBackend : "none";
            string state = guiReady ? "active" : "locked_or_blanked";
            string detail;
            if (guiReady)
            {
                detail = "Windows interactive desktop active (" + backend + (string.IsNullOrEmpty(_gpuName) ? "" : ", " + _gpuName) + ").";
            }
            else if (!string.IsNullOrEmpty(_lastWorkerError))
            {
                detail = "Windows Session 1 worker unavailable: " + _lastWorkerError;
            }
            else
            {
                detail = "Windows OpenSSH runs in Session 0. Sign in to the Windows desktop and click Wake & Activate Display to attach the interactive GUI worker.";
            }
            return new Dictionary<string, object>
            {
                { "status", "ready" },
                { "protocol_version", 2 },
                { "agent_sha256", _agentSha },
                { "platform", "windows" },
                { "os", "Windows " + Environment.OSVersion.Version.ToString() },
                { "hostname", Environment.MachineName },
                { "mac_address", GetPrimaryMacAddress() },
                { "pinned_root_realpath", _pinnedRoot },
                { "cwd", _cwd },
                { "has_display", guiReady },
                { "logical_width", _logicalW },
                { "logical_height", _logicalH },
                { "display_backend", backend },
                { "display_state", state },
                { "display_state_detail", detail },
                { "active_desktop_mode", "existing" },
                { "virtual_desktop_available", false },
                { "accessibility_granted", guiReady },
                { "screen_recording_granted", guiReady },
                { "guest_pid", Process.GetCurrentProcess().Id },
                { "gpu_name", _gpuName },
                { "capabilities", new Dictionary<string, object>
                    {
                        { "terminal", true },
                        { "files", true },
                        { "screen", guiReady },
                        { "gui", guiReady },
                        { "app_open", guiReady },
                        { "clipboard", guiReady }
                    }
                }
            };
        }

        private static Dictionary<string, object> MakeResult(string reqId, bool ok, string text = null, string error = null, Dictionary<string, object> metadata = null, string imgB64 = null, string imgMime = null)
        {
            var d = new Dictionary<string, object> { { "id", reqId }, { "kind", ok ? "result" : "error" }, { "ok", ok } };
            if (text != null) d["text"] = text;
            if (error != null) d["errorMessage"] = error;
            if (metadata != null) d["metadata"] = metadata;
            if (imgB64 != null) d["imageBase64"] = imgB64;
            if (imgMime != null) d["imageMimeType"] = imgMime;
            return d;
        }

        public void Run()
        {
            EnsureInteractiveWorker();
            _transport.SendJson(FrameTransport.KIND_RPC_EVENT, new Dictionary<string, object>
            {
                { "kind", "hello" },
                { "ok", true },
                { "metadata", BuildHelloMetadata() }
            }, 0);

            byte kind; uint sid; byte[] payload;
            while (_transport.RecvFrame(out kind, out sid, out payload))
            {
                if (kind == FrameTransport.KIND_RPC_REQUEST)
                {
                    var req = _transport.DecodeJson(payload);
                    if (req != null)
                    {
                        uint capturedSid = sid;
                        ThreadPool.QueueUserWorkItem(_ => HandleRequest(capturedSid, req));
                    }
                }
                else if (kind == FrameTransport.KIND_FILE_CHUNK)
                {
                    HandleFileChunk(sid, payload);
                }
                else if (kind == FrameTransport.KIND_RPC_CANCEL)
                {
                    var obj = _transport.DecodeJson(payload);
                    if (obj != null && obj.ContainsKey("operation_id"))
                    {
                        string opId = obj["operation_id"] as string ?? "";
                        Process p = null;
                        lock (_lock) _activeProcs.TryGetValue(opId, out p);
                        if (p != null) { try { p.Kill(); } catch { } }
                    }
                }
            }
            try { if (_workerTransport != null) _workerTransport.SendJson(FrameTransport.KIND_RPC_REQUEST, new Dictionary<string, object> { { "id", "stop" }, { "method", "screen.stream_stop" }, { "arguments", new Dictionary<string, object>() } }, 0); } catch { }
            try { if (_workerListener != null) _workerListener.Stop(); } catch { }
        }

        private void HandleFileChunk(uint sid, byte[] chunk)
        {
            UploadState st;
            lock (_lock) { if (!_uploads.TryGetValue(sid, out st)) return; }
            if (chunk.Length > 0)
            {
                st.Stream.Write(chunk, 0, chunk.Length);
                st.Hasher.TransformBlock(chunk, 0, chunk.Length, null, 0);
                st.Received += chunk.Length;
            }
            bool done = (chunk.Length == 0) || (st.ExpectedSize > 0 && st.Received >= st.ExpectedSize);
            if (done)
            {
                st.Stream.Flush();
                st.Stream.Dispose();
                st.Hasher.TransformFinalBlock(new byte[0], 0, 0);
                string gotSha = BitConverter.ToString(st.Hasher.Hash).Replace("-", "").ToLowerInvariant();
                st.Hasher.Dispose();
                lock (_lock) _uploads.Remove(sid);
                if (!string.IsNullOrEmpty(st.ExpectedSha) && !gotSha.Equals(st.ExpectedSha, StringComparison.OrdinalIgnoreCase))
                {
                    try { File.Delete(st.TempPath); } catch { }
                    _transport.SendJson(FrameTransport.KIND_FILE_ACK, new Dictionary<string, object>
                    {
                        { "transfer_id", st.TransferId }, { "stream_id", sid }, { "acked_offset", st.Received },
                        { "total_bytes", st.ExpectedSize }, { "sha256", gotSha }, { "committed", false }, { "error_message", "SHA256_MISMATCH" }
                    }, sid);
                    return;
                }
                if (File.Exists(st.FinalPath)) File.Delete(st.FinalPath);
                File.Move(st.TempPath, st.FinalPath);
                _transport.SendJson(FrameTransport.KIND_FILE_ACK, new Dictionary<string, object>
                {
                    { "transfer_id", st.TransferId }, { "stream_id", sid }, { "acked_offset", st.Received },
                    { "total_bytes", st.ExpectedSize }, { "sha256", gotSha }, { "committed", true }
                }, sid);
                return;
            }
            _transport.SendJson(FrameTransport.KIND_FILE_ACK, new Dictionary<string, object>
            {
                { "transfer_id", st.TransferId }, { "stream_id", sid }, { "acked_offset", st.Received },
                { "total_bytes", st.ExpectedSize }, { "committed", false }
            }, sid);
        }

        private void HandleRequest(uint sid, Dictionary<string, object> req)
        {
            string reqId = req.ContainsKey("id") ? (req["id"] as string ?? "") : "";
            string method = req.ContainsKey("method") ? (req["method"] as string ?? "") : "";
            var args = req.ContainsKey("arguments") ? (req["arguments"] as Dictionary<string, object> ?? new Dictionary<string, object>()) : new Dictionary<string, object>();
            Dictionary<string, object> resp;

            try
            {
                if (method == "hello" || method == "status" || method == "telemetry.snapshot")
                {
                    if (method == "status" && !_workerConnected && Process.GetCurrentProcess().SessionId == 0)
                    {
                        EnsureInteractiveWorker();
                    }
                    var meta = BuildHelloMetadata();
                    try
                    {
                        var di = new DriveInfo(Path.GetPathRoot(_pinnedRoot));
                        meta["disk_free_bytes"] = di.AvailableFreeSpace;
                        meta["disk_total_bytes"] = di.TotalSize;
                    }
                    catch { }
                    try
                    {
                        var mem = new NativeWin32.MEMORYSTATUSEX();
                        mem.dwLength = (uint)Marshal.SizeOf(typeof(NativeWin32.MEMORYSTATUSEX));
                        if (NativeWin32.GlobalMemoryStatusEx(ref mem))
                        {
                            meta["memory_total_bytes"] = (long)mem.ullTotalPhys;
                            meta["memory_available_bytes"] = (long)mem.ullAvailPhys;
                        }
                    }
                    catch { }
                    meta["cpu_count"] = Environment.ProcessorCount;
                    resp = MakeResult(reqId, true, method, null, meta);
                }
                else if (method == "display.wake")
                {
                    if (!_workerConnected && Process.GetCurrentProcess().SessionId == 0)
                    {
                        EnsureInteractiveWorker();
                    }
                    var meta = BuildHelloMetadata();
                    if (_workerConnected)
                    {
                        resp = MakeResult(reqId, true, "Windows interactive desktop worker attached.", null, meta);
                    }
                    else
                    {
                        resp = MakeResult(reqId, false, null, meta["display_state_detail"] as string ?? "Unable to attach interactive desktop worker.", meta);
                    }
                }
                else if (method == "display.dismiss_curtain")
                {
                    if (!_workerConnected && Process.GetCurrentProcess().SessionId == 0)
                    {
                        EnsureInteractiveWorker();
                    }
                    if (_workerConnected)
                    {
                        if (Process.GetCurrentProcess().SessionId != 0)
                        {
                            resp = InteractiveGuiWorker.HandleLocal(reqId, "display.dismiss_curtain", args, _transport, _hasFfmpegDda);
                        }
                        else
                        {
                            resp = ForwardToWorker(reqId, "display.dismiss_curtain", args, 8000);
                        }
                    }
                    else
                    {
                        var meta = BuildHelloMetadata();
                        resp = MakeResult(
                            reqId,
                            false,
                            null,
                            "WINLOGON_SECURE_DESKTOP: Windows is displaying the lock screen / Winlogon secure desktop. Unlock locally on the PC or connect via Microsoft RDP; Windows UIPI blocks unelevated input from typing passwords onto the secure desktop.",
                            meta
                        );
                    }
                }
                else if (method == "display.set_mode")
                {
                    resp = MakeResult(reqId, true, "Windows uses native Existing Desktop mode.", null, BuildHelloMetadata());
                }
                else if (method == "terminal.run")
                {
                    resp = HandleTerminalRun(reqId, sid, args);
                }
                else if (method == "file.list")
                {
                    string target = ResolvePinnedPath(args.ContainsKey("path") ? args["path"] as string : ".");
                    var entries = new List<Dictionary<string, object>>();
                    foreach (var d in Directory.GetDirectories(target))
                    {
                        var info = new DirectoryInfo(d);
                        entries.Add(new Dictionary<string, object> { { "name", info.Name }, { "type", "directory" }, { "size", 0 } });
                    }
                    foreach (var f in Directory.GetFiles(target))
                    {
                        var info = new FileInfo(f);
                        entries.Add(new Dictionary<string, object> { { "name", info.Name }, { "type", "file" }, { "size", info.Length } });
                    }
                    var res = new Dictionary<string, object> { { "path", target }, { "entries", entries } };
                    resp = MakeResult(reqId, true, new JavaScriptSerializer().Serialize(res), null, res);
                }
                else if (method == "file.read")
                {
                    string target = ResolvePinnedPath(args["path"] as string);
                    byte[] bytes = File.ReadAllBytes(target);
                    long offset = args.ContainsKey("offset") ? Convert.ToInt64(args["offset"]) : 0L;
                    int length = args.ContainsKey("length") ? Convert.ToInt32(args["length"]) : bytes.Length;
                    if (offset < 0) offset = 0;
                    if (length <= 0) length = 1048576;
                    if (offset >= bytes.Length)
                    {
                        resp = MakeResult(reqId, true, "", null, new Dictionary<string, object> {
                            { "size_bytes", 0 }, { "total_size", bytes.Length }, { "offset", offset }, { "eof", true }, { "content_base64", "" }
                        });
                    }
                    else
                    {
                        int count = (int)Math.Min((long)length, (long)bytes.Length - offset);
                        byte[] slice = new byte[count];
                        Buffer.BlockCopy(bytes, (int)offset, slice, 0, count);
                        string b64 = Convert.ToBase64String(slice);
                        bool eof = (offset + count) >= bytes.Length;
                        resp = MakeResult(reqId, true, b64, null, new Dictionary<string, object> {
                            { "size", count }, { "size_bytes", count }, { "total_size", bytes.Length }, { "offset", offset }, { "eof", eof }, { "content_base64", b64 }
                        });
                    }
                }
                else if (method == "file.write")
                {
                    string target = ResolvePinnedPath(args["path"] as string);
                    Directory.CreateDirectory(Path.GetDirectoryName(target));
                    string mode = args.ContainsKey("mode") ? (args["mode"] as string ?? "overwrite") : "overwrite";
                    byte[] bytes = args.ContainsKey("content_base64")
                        ? Convert.FromBase64String(args["content_base64"] as string ?? "")
                        : Encoding.UTF8.GetBytes(args["content"] as string ?? "");
                    if (mode == "create_exclusive" && File.Exists(target))
                    {
                        resp = MakeResult(reqId, false, null, "TARGET_ALREADY_EXISTS: File already exists.");
                    }
                    else if (mode == "append")
                    {
                        using (var fs = new FileStream(target, FileMode.Append, FileAccess.Write)) fs.Write(bytes, 0, bytes.Length);
                        long total = new FileInfo(target).Length;
                        resp = MakeResult(reqId, true, "Appended " + bytes.Length + " bytes.", null, new Dictionary<string, object> { { "bytes_written", bytes.Length }, { "total_size", total } });
                    }
                    else
                    {
                        File.WriteAllBytes(target, bytes);
                        resp = MakeResult(reqId, true, "Wrote " + bytes.Length + " bytes.", null, new Dictionary<string, object> { { "size", bytes.Length }, { "bytes_written", bytes.Length }, { "total_size", bytes.Length } });
                    }
                }
                else if (method == "file.stat")
                {
                    string target = ResolvePinnedPath(args.ContainsKey("path") ? args["path"] as string : ".");
                    var res = new Dictionary<string, object> { { "status", "ok" }, { "is_read_only_root", false } };
                    if (Directory.Exists(target))
                    {
                        res["exists"] = true; res["kind"] = "directory"; res["size_bytes"] = 0;
                    }
                    else if (File.Exists(target))
                    {
                        var info = new FileInfo(target);
                        res["exists"] = true; res["kind"] = "file"; res["size_bytes"] = info.Length;
                    }
                    else
                    {
                        res["exists"] = false; res["kind"] = "missing"; res["size_bytes"] = 0;
                    }
                    resp = MakeResult(reqId, true, new JavaScriptSerializer().Serialize(res), null, res);
                }
                else if (method == "file.copy")
                {
                    string src = ResolvePinnedPath(args["source_path"] as string);
                    string dst = ResolvePinnedPath(args["destination_path"] as string);
                    bool overwrite = args.ContainsKey("overwrite") && Convert.ToBoolean(args["overwrite"]);
                    Directory.CreateDirectory(Path.GetDirectoryName(dst));
                    File.Copy(src, dst, overwrite);
                    resp = MakeResult(reqId, true, new JavaScriptSerializer().Serialize(new Dictionary<string, object> { { "status", "ok" } }));
                }
                else if (method == "file.rename")
                {
                    string src = ResolvePinnedPath(args["source_path"] as string);
                    string dst = ResolvePinnedPath(args["destination_path"] as string);
                    bool overwrite = args.ContainsKey("overwrite") && Convert.ToBoolean(args["overwrite"]);
                    Directory.CreateDirectory(Path.GetDirectoryName(dst));
                    if (overwrite && File.Exists(dst)) File.Delete(dst);
                    if (Directory.Exists(src)) Directory.Move(src, dst);
                    else File.Move(src, dst);
                    resp = MakeResult(reqId, true, new JavaScriptSerializer().Serialize(new Dictionary<string, object> { { "status", "ok" } }));
                }
                else if (method == "file.mkdir")
                {
                    string target = ResolvePinnedPath(args["path"] as string);
                    Directory.CreateDirectory(target);
                    resp = MakeResult(reqId, true, "Created directory.");
                }
                else if (method == "file.delete")
                {
                    string target = ResolvePinnedPath(args["path"] as string);
                    if (Directory.Exists(target)) Directory.Delete(target, true);
                    else if (File.Exists(target)) File.Delete(target);
                    resp = MakeResult(reqId, true, "Deleted.");
                }
                else if (method == "bridge.begin_upload")
                {
                    string relPath = args.ContainsKey("target_path") ? (args["target_path"] as string) : (args.ContainsKey("path") ? (args["path"] as string) : "");
                    string target = ResolvePinnedPath(relPath);
                    Directory.CreateDirectory(Path.GetDirectoryName(target));
                    string tmp = target + ".shermanst.tmp";
                    string tid = args.ContainsKey("transfer_id") ? (args["transfer_id"] as string ?? reqId) : reqId;
                    long expSize = args.ContainsKey("expected_size") ? Convert.ToInt64(args["expected_size"]) : (args.ContainsKey("size") ? Convert.ToInt64(args["size"]) : 0);
                    string expSha = args.ContainsKey("expected_sha256") ? (args["expected_sha256"] as string ?? "") : (args.ContainsKey("sha256") ? (args["sha256"] as string ?? "") : "");
                    if (expSize < 0 || expSize > 67108864L)
                    {
                        resp = MakeResult(reqId, false, null, "PAYLOAD_TOO_LARGE: Transfer size (" + expSize + " bytes) exceeds 64 MiB bridge limit.");
                        _transport.SendJson(FrameTransport.KIND_RPC_RESPONSE, resp, sid);
                        return;
                    }
                    var st = new UploadState
                    {
                        TransferId = tid,
                        FinalPath = target,
                        TempPath = tmp,
                        Stream = File.Create(tmp),
                        ExpectedSize = expSize,
                        ExpectedSha = expSha,
                        Hasher = SHA256.Create()
                    };
                    lock (_lock) _uploads[sid] = st;
                    resp = MakeResult(reqId, true, "Upload ready.", null, new Dictionary<string, object> { { "stream_id", sid } });
                }
                else if (method == "bridge.begin_download")
                {
                    string relPath = args.ContainsKey("target_path") ? (args["target_path"] as string) : (args.ContainsKey("path") ? (args["path"] as string) : "");
                    string tid = args.ContainsKey("transfer_id") ? (args["transfer_id"] as string ?? reqId) : reqId;
                    string target = ResolvePinnedPath(relPath);
                    if (!File.Exists(target))
                    {
                        resp = MakeResult(reqId, false, null, "PATH_NOT_FOUND: Target file not found inside pinned root.");
                        _transport.SendJson(FrameTransport.KIND_RPC_RESPONSE, resp, sid);
                        return;
                    }
                    long totalBytes = new FileInfo(target).Length;
                    if (totalBytes > 67108864L)
                    {
                        resp = MakeResult(reqId, false, null, "PAYLOAD_TOO_LARGE: Target file (" + totalBytes + " bytes) exceeds 64 MiB bridge limit.",
                            new Dictionary<string, object> { { "total_bytes", totalBytes }, { "target_path", relPath } });
                        _transport.SendJson(FrameTransport.KIND_RPC_RESPONSE, resp, sid);
                        return;
                    }
                    byte[] bytes = File.ReadAllBytes(target);
                    string sha;
                    using (var h = SHA256.Create()) sha = BitConverter.ToString(h.ComputeHash(bytes)).Replace("-", "").ToLowerInvariant();
                    resp = MakeResult(reqId, true, "Download started.", null, new Dictionary<string, object> { { "total_bytes", (long)bytes.Length }, { "size", bytes.Length }, { "sha256", sha }, { "target_path", relPath } });
                    _transport.SendJson(FrameTransport.KIND_RPC_RESPONSE, resp, sid);
                    int off = 0;
                    while (off < bytes.Length)
                    {
                        int n = Math.Min(262144, bytes.Length - off);
                        byte[] chunk = new byte[n];
                        Buffer.BlockCopy(bytes, off, chunk, 0, n);
                        _transport.SendRaw(FrameTransport.KIND_FILE_CHUNK, sid, chunk);
                        off += n;
                    }
                    _transport.SendJson(FrameTransport.KIND_FILE_ACK, new Dictionary<string, object>
                    {
                        { "transfer_id", tid }, { "stream_id", sid }, { "acked_offset", (long)bytes.Length },
                        { "total_bytes", (long)bytes.Length }, { "sha256", sha }, { "committed", true }
                    }, sid);
                    return;
                }
                else if (method == "windows.registry_read")
                {
                    string hiveRaw = (args.ContainsKey("hive") ? args["hive"] as string : null ?? "").Trim().ToUpperInvariant();
                    string subkey = (args.ContainsKey("subkey") ? args["subkey"] as string : null ?? "").Replace('/', '\\').Trim('\\', ' ');
                    string valueName = args.ContainsKey("value_name") ? args["value_name"] as string : null;
                    if (hiveRaw == "HKLM" && (subkey.Equals("SAM", StringComparison.OrdinalIgnoreCase) || subkey.StartsWith("SAM\\", StringComparison.OrdinalIgnoreCase) || subkey.Equals("SECURITY", StringComparison.OrdinalIgnoreCase) || subkey.StartsWith("SECURITY\\", StringComparison.OrdinalIgnoreCase)))
                    {
                        resp = MakeResult(reqId, false, null, "SECURITY_BLOCK: Access to HKLM\\SAM and HKLM\\SECURITY is blocked.");
                    }
                    else
                    {
                        RegistryKey rootKey = hiveRaw == "HKLM" ? Registry.LocalMachine
                            : hiveRaw == "HKCU" ? Registry.CurrentUser
                            : hiveRaw == "HKCR" ? Registry.ClassesRoot
                            : hiveRaw == "HKU" ? Registry.Users
                            : hiveRaw == "HKCC" ? Registry.CurrentConfig : null;
                        if (rootKey == null || string.IsNullOrEmpty(subkey))
                        {
                            resp = MakeResult(reqId, false, null, "Invalid registry hive or subkey.");
                        }
                        else
                        {
                            using (var key = rootKey.OpenSubKey(subkey, false))
                            {
                                if (key == null)
                                {
                                    resp = MakeResult(reqId, false, null, "PATH_NOT_FOUND: Registry subkey not found.");
                                }
                                else if (!string.IsNullOrEmpty(valueName))
                                {
                                    object val = key.GetValue(valueName, null, RegistryValueOptions.DoNotExpandEnvironmentNames);
                                    if (val == null)
                                    {
                                        resp = MakeResult(reqId, false, null, "PATH_NOT_FOUND: Registry value not found.");
                                    }
                                    else
                                    {
                                        string kindStr = key.GetValueKind(valueName).ToString();
                                        byte[] b = val as byte[];
                                        string displayVal = (b != null) ? BitConverter.ToString(b, 0, Math.Min(b.Length, 256)) : Convert.ToString(val);
                                        resp = MakeResult(reqId, true, displayVal, null, new Dictionary<string, object> { { "hive", hiveRaw }, { "subkey", subkey }, { "value_name", valueName }, { "kind", kindStr }, { "value", displayVal } });
                                    }
                                }
                                else
                                {
                                    var valNames = key.GetValueNames();
                                    var subNames = key.GetSubKeyNames();
                                    resp = MakeResult(reqId, true, "Read registry key " + hiveRaw + "\\" + subkey, null, new Dictionary<string, object> { { "hive", hiveRaw }, { "subkey", subkey }, { "value_names", valNames }, { "subkeys", subNames } });
                                }
                            }
                        }
                    }
                }
                else if (method == "screen.capture" || method == "screen.stream_start" || method == "screen.stream_stop" ||
                         method == "gui.click" || method == "gui.drag" || method == "gui.scroll" || method == "gui.type" || method == "gui.hotkey" ||
                         method == "gui.move" || method == "clipboard.get" || method == "clipboard.set" || method == "app.open" ||
                         method == "app.list" || method == "app.quit" ||
                         method == "window.list" || method == "window.focus" || method == "window.move" || method == "window.resize" || method == "window.minimize" ||
                         method == "gui.inspect" || method == "gui.click_element" || method == "gui.type_element")
                {
                    if (Process.GetCurrentProcess().SessionId != 0)
                    {
                        resp = InteractiveGuiWorker.HandleLocal(reqId, method, args, _transport, _hasFfmpegDda);
                    }
                    else
                    {
                        resp = ForwardToWorker(reqId, method, args, method == "screen.capture" ? 12000 : 10000);
                    }
                }
                else
                {
                    resp = MakeResult(reqId, false, null, "Unknown method: " + method);
                }
            }
            catch (FileNotFoundException fnf)
            {
                resp = MakeResult(reqId, false, null, "PATH_NOT_FOUND: " + fnf.Message);
            }
            catch (DirectoryNotFoundException dnf)
            {
                resp = MakeResult(reqId, false, null, "PATH_NOT_FOUND: " + dnf.Message);
            }
            catch (UnauthorizedAccessException ua)
            {
                string msg = ua.Message ?? "";
                bool hasCode = msg.StartsWith("PATH_TRAVERSAL_BLOCKED:") || msg.StartsWith("SYMLINK_BLOCKED:") || msg.StartsWith("PERMISSION_DENIED:");
                resp = MakeResult(reqId, false, null, hasCode ? msg : ("PERMISSION_DENIED: " + msg));
            }
            catch (ArgumentException ae)
            {
                string msg = ae.Message ?? "";
                resp = MakeResult(reqId, false, null, msg.StartsWith("INVALID_ARGUMENT:") ? msg : ("INVALID_ARGUMENT: " + msg));
            }
            catch (Exception ex)
            {
                resp = MakeResult(reqId, false, null, ex.Message);
            }
            _transport.SendJson(FrameTransport.KIND_RPC_RESPONSE, resp, sid);
        }

        private Dictionary<string, object> HandleTerminalRun(string reqId, uint sid, Dictionary<string, object> args)
        {
            const int MaxCaptureBytes = 128 * 1024;
            long remoteStartedAtMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            string cmd = args.ContainsKey("command") ? (args["command"] as string ?? "") : "";
            string opId = args.ContainsKey("operation_id") ? (args["operation_id"] as string ?? reqId) : reqId;
            int timeoutSec = args.ContainsKey("timeout_seconds") ? Math.Max(1, Math.Min(300, Convert.ToInt32(args["timeout_seconds"]))) : 60;
            var p = new Process();
            p.StartInfo.FileName = "powershell.exe";
            p.StartInfo.Arguments = "-NoLogo -NoProfile -NonInteractive -InputFormat None -Command \"" + cmd.Replace("\"", "\\\"") + "\"";
            p.StartInfo.WorkingDirectory = _cwd;
            p.StartInfo.UseShellExecute = false;
            p.StartInfo.RedirectStandardInput = true;
            p.StartInfo.RedirectStandardOutput = true;
            p.StartInfo.RedirectStandardError = true;
            p.StartInfo.CreateNoWindow = true;
            p.Start();
            try { p.StandardInput.Close(); } catch { }
            lock (_lock) _activeProcs[opId] = p;
            try
            {
                var stdoutBuf = new StringBuilder();
                var stderrBuf = new StringBuilder();
                long totalOutBytes = 0;
                long totalErrBytes = 0;
                bool outTrunc = false;
                bool errTrunc = false;
                object bufLock = new object();
                p.OutputDataReceived += (s, e) =>
                {
                    if (e.Data == null) return;
                    string line = e.Data + "\n";
                    int byteCount = Encoding.UTF8.GetByteCount(line);
                    lock (bufLock)
                    {
                        totalOutBytes += byteCount;
                        int curBytes = Encoding.UTF8.GetByteCount(stdoutBuf.ToString());
                        if (curBytes < MaxCaptureBytes)
                        {
                            if (curBytes + byteCount <= MaxCaptureBytes)
                            {
                                stdoutBuf.Append(line);
                            }
                            else
                            {
                                int take = Math.Max(0, (MaxCaptureBytes - curBytes) / 2);
                                if (take > 0) stdoutBuf.Append(line.Substring(0, Math.Min(line.Length, take)));
                                outTrunc = true;
                            }
                        }
                        else
                        {
                            outTrunc = true;
                        }
                    }
                };
                p.ErrorDataReceived += (s, e) =>
                {
                    if (e.Data == null) return;
                    string line = e.Data + "\n";
                    int byteCount = Encoding.UTF8.GetByteCount(line);
                    lock (bufLock)
                    {
                        totalErrBytes += byteCount;
                        int curBytes = Encoding.UTF8.GetByteCount(stderrBuf.ToString());
                        if (curBytes < MaxCaptureBytes)
                        {
                            if (curBytes + byteCount <= MaxCaptureBytes)
                            {
                                stderrBuf.Append(line);
                            }
                            else
                            {
                                int take = Math.Max(0, (MaxCaptureBytes - curBytes) / 2);
                                if (take > 0) stderrBuf.Append(line.Substring(0, Math.Min(line.Length, take)));
                                errTrunc = true;
                            }
                        }
                        else
                        {
                            errTrunc = true;
                        }
                    }
                };
                p.BeginOutputReadLine();
                p.BeginErrorReadLine();
                bool timedOut = false;
                if (!p.WaitForExit(timeoutSec * 1000))
                {
                    timedOut = true;
                    try { p.Kill(); } catch { }
                }
                else
                {
                    p.WaitForExit();
                }
                string stdoutStr;
                string stderrStr;
                lock (bufLock)
                {
                    stdoutStr = stdoutBuf.ToString();
                    stderrStr = stderrBuf.ToString();
                }
                int exitCode = timedOut ? -1 : p.ExitCode;
                bool anyTrunc = outTrunc || errTrunc;
                return MakeResult(reqId, true, stdoutStr, null, new Dictionary<string, object>
                {
                    { "exit_code", exitCode },
                    { "stdout", stdoutStr },
                    { "stderr", stderrStr },
                    { "truncated", anyTrunc },
                    { "stdout_truncated", outTrunc },
                    { "stderr_truncated", errTrunc },
                    { "total_stdout_bytes", totalOutBytes },
                    { "total_stderr_bytes", totalErrBytes },
                    { "capture_limit_bytes", MaxCaptureBytes },
                    { "timed_out", timedOut },
                    { "working_directory", _cwd },
                    { "cwd", _cwd },
                    { "remote_started_at_ms", remoteStartedAtMs }
                });
            }
            finally
            {
                lock (_lock) _activeProcs.Remove(opId);
            }
        }
    }

    public static class InteractiveGuiWorker
    {
        private static readonly object _streamLock = new object();
        private static volatile bool _streamRunning = false;
        private static Thread _streamThread = null;
        private static Process _ffmpegProc = null;
        private static uint _frameSeq = 0;

        public static void RunBridgeClient(int port, string token)
        {
            try { NativeWin32.SetProcessDPIAware(); } catch { }
            bool hasDda = false;
            try
            {
                var p = new Process();
                p.StartInfo.FileName = "ffmpeg";
                p.StartInfo.Arguments = "-hide_banner -filters";
                p.StartInfo.UseShellExecute = false;
                p.StartInfo.RedirectStandardInput = true;
                p.StartInfo.RedirectStandardOutput = true;
                p.StartInfo.RedirectStandardError = true;
                p.StartInfo.CreateNoWindow = true;
                p.Start();
                try { p.StandardInput.Close(); } catch { }
                string o = p.StandardOutput.ReadToEnd();
                p.WaitForExit(2500);
                hasDda = (p.ExitCode == 0 && o.IndexOf("ddagrab", StringComparison.OrdinalIgnoreCase) >= 0);
            }
            catch { }

            var client = new TcpClient();
            client.NoDelay = true;
            client.Connect(IPAddress.Loopback, port);
            var stream = client.GetStream();
            var ft = new FrameTransport(stream, stream);
            var bounds = NativeWin32.GetPrimaryBounds();
            ft.SendJson(FrameTransport.KIND_RPC_EVENT, new Dictionary<string, object>
            {
                { "token", token },
                { "logical_width", bounds.Width },
                { "logical_height", bounds.Height },
                { "display_backend", hasDda ? "windows_dxgi" : "windows_gdi" }
            }, 0);

            byte kind; uint sid; byte[] payload;
            while (ft.RecvFrame(out kind, out sid, out payload))
            {
                if (kind == FrameTransport.KIND_RPC_REQUEST)
                {
                    var req = ft.DecodeJson(payload);
                    if (req != null)
                    {
                        string reqId = req.ContainsKey("id") ? (req["id"] as string ?? "") : "";
                        string method = req.ContainsKey("method") ? (req["method"] as string ?? "") : "";
                        var args = req.ContainsKey("arguments") ? (req["arguments"] as Dictionary<string, object> ?? new Dictionary<string, object>()) : new Dictionary<string, object>();
                        var resp = HandleLocal(reqId, method, args, ft, hasDda);
                        ft.SendJson(FrameTransport.KIND_RPC_RESPONSE, resp, 0);
                    }
                }
            }
            StopStream();
            client.Close();
        }

        public static void StopStream()
        {
            _streamRunning = false;
            lock (_streamLock)
            {
                if (_ffmpegProc != null)
                {
                    try { _ffmpegProc.Kill(); } catch { }
                    _ffmpegProc = null;
                }
            }
            var t = _streamThread;
            _streamThread = null;
            if (t != null && t.IsAlive && t != Thread.CurrentThread) t.Join(1200);
        }

        private static void StartStream(FrameTransport ft, int fps, int maxWidth, int quality, bool hasDda)
        {
            StopStream();
            _streamRunning = true;
            _streamThread = new Thread(() =>
            {
                if (hasDda)
                {
                    if (RunFfmpegDdaStream(ft, fps, maxWidth, quality)) return;
                }
                RunGdiStream(ft, Math.Min(fps, 20), maxWidth, quality);
            }) { IsBackground = true };
            _streamThread.Start();
        }

        private static bool EmitVideoFrame(FrameTransport ft, int w, int h, byte[] jpeg, ref string lastHash, ref DateTime lastSent)
        {
            if (jpeg == null || jpeg.Length == 0 || jpeg.Length > FrameTransport.MAX_PAYLOAD - 8) return true;
            string hash;
            using (var md5 = MD5.Create()) hash = BitConverter.ToString(md5.ComputeHash(jpeg));
            var now = DateTime.UtcNow;
            if (hash == lastHash && (now - lastSent).TotalSeconds < 3.0) return true;
            lastHash = hash;
            lastSent = now;
            _frameSeq++;
            byte[] payload = new byte[8 + jpeg.Length];
            payload[0] = (byte)((w >> 8) & 0xFF);
            payload[1] = (byte)(w & 0xFF);
            payload[2] = (byte)((h >> 8) & 0xFF);
            payload[3] = (byte)(h & 0xFF);
            payload[4] = (byte)((_frameSeq >> 24) & 0xFF);
            payload[5] = (byte)((_frameSeq >> 16) & 0xFF);
            payload[6] = (byte)((_frameSeq >> 8) & 0xFF);
            payload[7] = (byte)(_frameSeq & 0xFF);
            Buffer.BlockCopy(jpeg, 0, payload, 8, jpeg.Length);
            return ft.SendRaw(FrameTransport.KIND_VIDEO_FRAME, 0, payload);
        }

        private static bool RunFfmpegDdaStream(FrameTransport ft, int fps, int maxWidth, int quality)
        {
            try
            {
                var bounds = NativeWin32.GetPrimaryBounds();
                int qv = Math.Max(2, Math.Min(18, (int)Math.Round((100 - quality) / 4.5) + 2));
                var p = new Process();
                p.StartInfo.FileName = "ffmpeg";
                p.StartInfo.Arguments = string.Format(
                    "-hide_banner -loglevel error -fflags nobuffer -flags low_delay -f lavfi -i ddagrab=framerate={0}:draw_mouse=1 -vf \"hwdownload,format=bgra,scale=w='min(iw,{1})':h=-2:flags=fast_bilinear\" -f image2pipe -vcodec mjpeg -q:v {2} -",
                    fps, maxWidth, qv);
                p.StartInfo.UseShellExecute = false;
                p.StartInfo.RedirectStandardInput = true;
                p.StartInfo.RedirectStandardOutput = true;
                p.StartInfo.RedirectStandardError = true;
                p.StartInfo.CreateNoWindow = true;
                p.Start();
                try { p.StandardInput.Close(); } catch { }
                lock (_streamLock) _ffmpegProc = p;
                var ms = new List<byte>(262144);
                byte[] chunk = new byte[131072];
                string lastHash = null;
                DateTime lastSent = DateTime.MinValue;
                bool emittedAny = false;
                var stdout = p.StandardOutput.BaseStream;
                while (_streamRunning)
                {
                    int n = stdout.Read(chunk, 0, chunk.Length);
                    if (n <= 0) break;
                    for (int i = 0; i < n; i++) ms.Add(chunk[i]);
                    byte[] latest = null;
                    while (true)
                    {
                        int soi = FindMarker(ms, 0, 0xFF, 0xD8);
                        if (soi < 0) { if (ms.Count > 4) ms.RemoveRange(0, ms.Count - 2); break; }
                        if (soi > 0) ms.RemoveRange(0, soi);
                        int eoi = FindMarker(ms, 2, 0xFF, 0xD9);
                        if (eoi < 0) { if (ms.Count > 2097152) ms.Clear(); break; }
                        latest = ms.GetRange(0, eoi + 2).ToArray();
                        ms.RemoveRange(0, eoi + 2);
                    }
                    if (latest != null)
                    {
                        emittedAny = true;
                        if (!EmitVideoFrame(ft, bounds.Width, bounds.Height, latest, ref lastHash, ref lastSent)) break;
                    }
                }
                try { p.Kill(); } catch { }
                return emittedAny;
            }
            catch { return false; }
        }

        private static int FindMarker(List<byte> buf, int start, byte b0, byte b1)
        {
            for (int i = start; i < buf.Count - 1; i++)
            {
                if (buf[i] == b0 && buf[i + 1] == b1) return i;
            }
            return -1;
        }

        private static void RunGdiStream(FrameTransport ft, int fps, int maxWidth, int quality)
        {
            int intervalMs = Math.Max(40, 1000 / Math.Max(1, fps));
            string lastHash = null;
            DateTime lastSent = DateTime.MinValue;
            while (_streamRunning)
            {
                var t0 = DateTime.UtcNow;
                try
                {
                    int w, h;
                    byte[] jpeg = ScreenGrabber.CaptureJpeg(maxWidth, quality, out w, out h);
                    if (!EmitVideoFrame(ft, w, h, jpeg, ref lastHash, ref lastSent)) break;
                }
                catch { Thread.Sleep(250); }
                int elapsed = (int)(DateTime.UtcNow - t0).TotalMilliseconds;
                if (elapsed < intervalMs) Thread.Sleep(intervalMs - elapsed);
            }
        }

        public static Dictionary<string, object> HandleLocal(string reqId, string method, Dictionary<string, object> args, FrameTransport ft, bool hasDda)
        {
            try
            {
                if (method == "screen.stream_start")
                {
                    int fps = args.ContainsKey("fps") ? Convert.ToInt32(args["fps"]) : 20;
                    int maxW = args.ContainsKey("max_width") ? Convert.ToInt32(args["max_width"]) : 1280;
                    int q = args.ContainsKey("quality") ? Convert.ToInt32(args["quality"]) : 65;
                    StartStream(ft, fps, maxW, q, hasDda);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Windows video stream started." } };
                }
                if (method == "screen.stream_stop")
                {
                    StopStream();
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Windows video stream stopped." } };
                }
                if (method == "display.dismiss_curtain")
                {
                    IntPtr fg = NativeWin32.GetForegroundWindow();
                    if (fg == IntPtr.Zero)
                    {
                        return new Dictionary<string, object> {
                            { "id", reqId }, { "kind", "error" }, { "ok", false },
                            { "errorMessage", "UNSUPPORTED_STATE: Unable to verify interactive desktop or lock curtain state (no foreground window handle)." }
                        };
                    }
                    var clsBuf = new StringBuilder(128);
                    NativeWin32.GetClassNameW(fg, clsBuf, clsBuf.Capacity);
                    string clsName = clsBuf.ToString();
                    bool looksLikeLockCurtain =
                        clsName.IndexOf("LockScreen", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        clsName.IndexOf("Windows.UI.Core.CoreWindow", StringComparison.OrdinalIgnoreCase) >= 0 ||
                        clsName.IndexOf("ApplicationFrameWindow", StringComparison.OrdinalIgnoreCase) >= 0;
                    if (!looksLikeLockCurtain)
                    {
                        return new Dictionary<string, object> {
                            { "id", reqId }, { "kind", "error" }, { "ok", false },
                            { "errorMessage", "UNSUPPORTED_STATE: Foreground window does not match a verified Windows lock curtain state (" + clsName + ")." }
                        };
                    }
                    var bounds = NativeWin32.GetPrimaryBounds();
                    int cx = Math.Max(1, bounds.Width / 2);
                    int startY = Math.Max(1, (int)Math.Round(bounds.Height * 0.80));
                    int endY = Math.Max(1, (int)Math.Round(bounds.Height * 0.25));
                    NativeWin32.Hotkey(new List<string> { "space" });
                    Thread.Sleep(120);
                    NativeWin32.Drag(cx, startY, cx, endY, "left");
                    Thread.Sleep(120);
                    NativeWin32.Hotkey(new List<string> { "return" });
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Sent lock screen curtain dismiss input (Space + upward swipe)." } };
                }
                if (method == "screen.capture")
                {
                    int rawMaxW = args.ContainsKey("max_width") ? Convert.ToInt32(args["max_width"]) : 1280;
                    int maxW = Math.Max(320, Math.Min(3840, rawMaxW));
                    int w, h, imgW, imgH;
                    byte[] jpeg = ScreenGrabber.CaptureJpeg(maxW, 75, out w, out h, out imgW, out imgH);
                    return new Dictionary<string, object>
                    {
                        { "id", reqId }, { "kind", "result" }, { "ok", true },
                        { "imageBase64", Convert.ToBase64String(jpeg) },
                        { "imageMimeType", "image/jpeg" },
                        { "metadata", new Dictionary<string, object> {
                            { "display_id", 1 },
                            { "logical_width", w },
                            { "logical_height", h },
                            { "image_width", imgW },
                            { "image_height", imgH },
                            { "scale_factor", 1.0 }
                        } }
                    };
                }
                if (method == "gui.click")
                {
                    int x = (int)Math.Round(Convert.ToDouble(args["x"]));
                    int y = (int)Math.Round(Convert.ToDouble(args["y"]));
                    string btn = args.ContainsKey("button") ? (args["button"] as string ?? "left").ToLowerInvariant() : "left";
                    NativeWin32.Click(x, y, btn);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Clicked" } };
                }
                if (method == "gui.move")
                {
                    int x = (int)Math.Round(Convert.ToDouble(args["x"]));
                    int y = (int)Math.Round(Convert.ToDouble(args["y"]));
                    int dwell = args.ContainsKey("dwell_ms") ? Convert.ToInt32(args["dwell_ms"]) : 0;
                    NativeWin32.Move(x, y, dwell);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Moved" } };
                }
                if (method == "gui.drag")
                {
                    int sx = (int)Math.Round(Convert.ToDouble(args["start_x"]));
                    int sy = (int)Math.Round(Convert.ToDouble(args["start_y"]));
                    int ex = (int)Math.Round(Convert.ToDouble(args["end_x"]));
                    int ey = (int)Math.Round(Convert.ToDouble(args["end_y"]));
                    string btn = args.ContainsKey("button") ? (args["button"] as string ?? "left").ToLowerInvariant() : "left";
                    NativeWin32.Drag(sx, sy, ex, ey, btn);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Dragged" } };
                }
                if (method == "gui.scroll")
                {
                    int x = (int)Math.Round(Convert.ToDouble(args["x"]));
                    int y = (int)Math.Round(Convert.ToDouble(args["y"]));
                    int dx = args.ContainsKey("delta_x") ? Convert.ToInt32(args["delta_x"]) : 0;
                    int dy = args.ContainsKey("delta_y") ? Convert.ToInt32(args["delta_y"]) : 0;
                    NativeWin32.Scroll(x, y, dx, dy);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Scrolled" } };
                }
                if (method == "gui.type")
                {
                    string text = args.ContainsKey("text") ? (args["text"] as string ?? "") : "";
                    bool pressEnter = args.ContainsKey("press_enter") && Convert.ToBoolean(args["press_enter"]);
                    NativeWin32.TypeText(text, pressEnter);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Typed" } };
                }
                if (method == "gui.hotkey")
                {
                    var raw = args.ContainsKey("keys") ? (args["keys"] as object[]) : null;
                    var list = new List<string>();
                    if (raw != null) foreach (var o in raw) list.Add(Convert.ToString(o));
                    bool ok = NativeWin32.Hotkey(list);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", ok ? "result" : "error" }, { "ok", ok }, { ok ? "text" : "errorMessage", ok ? "Sent hotkey" : "Unsupported hotkey" } };
                }
                if (method == "clipboard.get")
                {
                    string clip = "";
                    var t = new Thread(() => { try { clip = Clipboard.ContainsText() ? Clipboard.GetText() : ""; } catch { } });
                    t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join(2000);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", clip } };
                }
                if (method == "clipboard.set")
                {
                    string txt = args.ContainsKey("text") ? (args["text"] as string ?? "") : "";
                    var t = new Thread(() => { try { Clipboard.SetText(txt); } catch { } });
                    t.SetApartmentState(ApartmentState.STA); t.Start(); t.Join(2000);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Clipboard updated" } };
                }
                if (method == "app.open")
                {
                    string target = args.ContainsKey("bundle_identifier") ? (args["bundle_identifier"] as string ?? "") : "";
                    if (string.IsNullOrWhiteSpace(target)) return new Dictionary<string, object> { { "id", reqId }, { "kind", "error" }, { "ok", false }, { "errorMessage", "Missing app name." } };
                    Process.Start(new ProcessStartInfo(target) { UseShellExecute = true });
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Launched " + target } };
                }
                if (method == "app.list")
                {
                    var wins = NativeWin32.ListWindows(null, true);
                    var apps = new List<Dictionary<string, object>>();
                    var seen = new HashSet<int>();
                    foreach (var w in wins)
                    {
                        int pid = Convert.ToInt32(w["pid"]);
                        if (seen.Add(pid))
                        {
                            apps.Add(new Dictionary<string, object> { { "bundle_identifier", w["app_bundle_id"] }, { "name", w["app_name"] }, { "pid", pid }, { "is_active", false } });
                        }
                    }
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Listed " + apps.Count + " app(s)." }, { "metadata", new Dictionary<string, object> { { "app_count", apps.Count }, { "applications", apps } } } };
                }
                if (method == "app.quit")
                {
                    string target = args.ContainsKey("bundle_identifier") ? (args["bundle_identifier"] as string ?? "") : "";
                    bool force = args.ContainsKey("force") && Convert.ToBoolean(args["force"]);
                    int count = 0;
                    foreach (var p in Process.GetProcessesByName(target.Replace(".exe", "")))
                    {
                        try { if (force) p.Kill(); else p.CloseMainWindow(); count++; } catch { }
                    }
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", count > 0 ? "result" : "error" }, { "ok", count > 0 }, { count > 0 ? "text" : "errorMessage", count > 0 ? "Signaled " + target : "No matching Windows process found." } };
                }
                if (method == "window.list")
                {
                    string filter = args.ContainsKey("app_bundle_id") ? args["app_bundle_id"] as string : null;
                    bool incMin = args.ContainsKey("include_minimized") && Convert.ToBoolean(args["include_minimized"]);
                    var wins = NativeWin32.ListWindows(filter, incMin);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Listed " + wins.Count + " window(s)." }, { "metadata", new Dictionary<string, object> { { "window_count", wins.Count }, { "windows", wins } } } };
                }
                if (method == "window.focus" || method == "window.move" || method == "window.resize" || method == "window.minimize")
                {
                    string filter = args.ContainsKey("app_bundle_id") ? args["app_bundle_id"] as string : null;
                    string titleFilter = args.ContainsKey("title_contains") ? args["title_contains"] as string : null;
                    long widWanted = args.ContainsKey("window_id") ? Convert.ToInt64(args["window_id"]) : 0;
                    var wins = NativeWin32.ListWindows(filter, true);
                    Dictionary<string, object> match = null;
                    foreach (var w in wins)
                    {
                        if (widWanted != 0 && Convert.ToInt64(w["window_id"]) == widWanted) { match = w; break; }
                        if (!string.IsNullOrEmpty(titleFilter) && Convert.ToString(w["title"]).IndexOf(titleFilter, StringComparison.OrdinalIgnoreCase) >= 0) { match = w; break; }
                        if (match == null && !string.IsNullOrEmpty(filter)) { match = w; }
                    }
                    if (match == null) return new Dictionary<string, object> { { "id", reqId }, { "kind", "error" }, { "ok", false }, { "errorMessage", "WINDOW_NOT_FOUND" } };
                    IntPtr hWnd = new IntPtr(Convert.ToInt64(match["window_id"]));
                    if (method == "window.focus") { NativeWin32.ShowWindow(hWnd, 9); NativeWin32.SetForegroundWindow(hWnd); }
                    else if (method == "window.minimize") { NativeWin32.ShowWindow(hWnd, 6); }
                    else
                    {
                        NativeWin32.RECT r; NativeWin32.GetWindowRect(hWnd, out r);
                        int nx = args.ContainsKey("x") ? Convert.ToInt32(args["x"]) : r.Left;
                        int ny = args.ContainsKey("y") ? Convert.ToInt32(args["y"]) : r.Top;
                        int nw = args.ContainsKey("width") ? Convert.ToInt32(args["width"]) : Math.Max(100, r.Right - r.Left);
                        int nh = args.ContainsKey("height") ? Convert.ToInt32(args["height"]) : Math.Max(100, r.Bottom - r.Top);
                        NativeWin32.MoveWindow(hWnd, nx, ny, nw, nh, true);
                    }
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Applied " + method + " on Windows target." } };
                }
                if (method == "gui.inspect")
                {
                    int maxE = args.ContainsKey("max_elements") ? Convert.ToInt32(args["max_elements"]) : 120;
                    var els = NativeWin32.InspectForegroundControls(Math.Max(1, Math.Min(300, maxE)));
                    string snapId = "winui-" + Guid.NewGuid().ToString("N").Substring(0, 10);
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Inspected " + els.Count + " Windows control(s)." }, { "metadata", new Dictionary<string, object> { { "snapshot_id", snapId }, { "element_count", els.Count }, { "elements", els } } } };
                }
                if (method == "gui.click_element" || method == "gui.type_element")
                {
                    var els = NativeWin32.InspectForegroundControls(200);
                    string eid = args.ContainsKey("element_id") ? args["element_id"] as string : null;
                    var sel = args.ContainsKey("selector") ? args["selector"] as Dictionary<string, object> : null;
                    Dictionary<string, object> target = null;
                    foreach (var el in els)
                    {
                        if (!string.IsNullOrEmpty(eid) && Convert.ToString(el["element_id"]) == eid) { target = el; break; }
                        if (sel != null)
                        {
                            string t = sel.ContainsKey("title_contains") ? Convert.ToString(sel["title_contains"]) : null;
                            if (!string.IsNullOrEmpty(t) && Convert.ToString(el["title"]).IndexOf(t, StringComparison.OrdinalIgnoreCase) >= 0) { target = el; break; }
                        }
                    }
                    if (target == null) return new Dictionary<string, object> { { "id", reqId }, { "kind", "error" }, { "ok", false }, { "errorMessage", "ELEMENT_NOT_FOUND on Windows target." } };
                    var b = target["bounds"] as Dictionary<string, object>;
                    int cx = Convert.ToInt32(b["x"]) + Convert.ToInt32(b["width"]) / 2;
                    int cy = Convert.ToInt32(b["y"]) + Convert.ToInt32(b["height"]) / 2;
                    NativeWin32.Click(cx, cy, method == "gui.click_element" && args.ContainsKey("button") ? Convert.ToString(args["button"]) : "left");
                    if (method == "gui.type_element")
                    {
                        NativeWin32.TypeText(args.ContainsKey("text") ? Convert.ToString(args["text"]) : "", args.ContainsKey("press_enter") && Convert.ToBoolean(args["press_enter"]));
                    }
                    return new Dictionary<string, object> { { "id", reqId }, { "kind", "result" }, { "ok", true }, { "text", "Executed " + method + " on " + target["element_id"] } };
                }
            }
            catch (Exception ex)
            {
                return new Dictionary<string, object> { { "id", reqId }, { "kind", "error" }, { "ok", false }, { "errorMessage", ex.Message } };
            }
            return new Dictionary<string, object> { { "id", reqId }, { "kind", "error" }, { "ok", false }, { "errorMessage", "Unsupported GUI method: " + method } };
        }
    }
}
'@

$sha = ""
try {
    $sha = (Get-FileHash -Path $PSCommandPath -Algorithm SHA256).Hash.ToLowerInvariant()
} catch {
    $sha = $env:SHERMANST_AGENT_SHA256
}

$scriptDir = Split-Path -Parent $PSCommandPath
$dllTag = if ($sha.Length -ge 16) { $sha.Substring(0, 16) } else { "default" }
$dllPath = Join-Path $scriptDir ("ShermanStWinAgent-" + $dllTag + ".dll")

if (Test-Path -LiteralPath $dllPath -PathType Leaf) {
    try {
        Add-Type -Path $dllPath | Out-Null
    } catch {
        Add-Type -TypeDefinition $CSharpSource -ReferencedAssemblies System.Drawing, System.Windows.Forms, System.Web.Extensions | Out-Null
    }
} else {
    try {
        $tmpDll = Join-Path $scriptDir (".ShermanStWinAgent-" + [Guid]::NewGuid().ToString("N") + ".dll")
        Add-Type -TypeDefinition $CSharpSource -ReferencedAssemblies System.Drawing, System.Windows.Forms, System.Web.Extensions -OutputAssembly $tmpDll -OutputType Library | Out-Null
        Move-Item -LiteralPath $tmpDll -Destination $dllPath -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $dllPath -PathType Leaf) {
            Add-Type -Path $dllPath | Out-Null
        } else {
            Add-Type -Path $tmpDll | Out-Null
        }
    } catch {
        Add-Type -TypeDefinition $CSharpSource -ReferencedAssemblies System.Drawing, System.Windows.Forms, System.Web.Extensions | Out-Null
    }
}

if ($GuiWorker) {
    [ShermanStWinAgent.InteractiveGuiWorker]::RunBridgeClient($BridgePort, $BridgeToken)
    exit 0
}

$hostAgent = New-Object ShermanStWinAgent.WinAgentHost($Root, $PSCommandPath, $sha)
$hostAgent.Run()
"""#
}
