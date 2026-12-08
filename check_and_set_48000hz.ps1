param(
    [switch]$NoSound,
    [switch]$NoPause,
    [Parameter(ValueFromRemainingArguments=$true)]
    [string[]]$ExtraArgs
)
if ($ExtraArgs -contains "--no-sound") { $NoSound = $true }

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$TargetRate = 48000
$YsusbCpPath = "C:\Program Files (x86)\Yamaha\Yamaha Steinberg USB Driver\ysusb_cp.exe"

#region C# Interop Helpers (CoreAudio + Win32)
$csharpCode = @'
using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public class Ag03AudioTool {
    // --- CoreAudio COM ---
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    private class MMDeviceEnumerator {}

    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, int dwStateMask, out IntPtr ppDevices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice ppEndpoint);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IMMDevice ppDevice);
    }

    [Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice {
        [PreserveSig] int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
        [PreserveSig] int OpenPropertyStore(int stgmAccess, out IPropertyStore ppProperties);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
    }

    [Guid("886d8eeb-8cf2-4446-8d02-cdba1dbdcf99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPropertyStore {
        [PreserveSig] int GetCount(out int cProps);
        [PreserveSig] int GetAt(int iProp, out PROPERTYKEY pkey);
        [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT pv);
    }

    [Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioClient {
        [PreserveSig] int Initialize(int shareMode, int streamFlags, long hnsBufferDuration, long hnsPeriodicity, IntPtr pFormat, IntPtr audioSessionGuid);
        [PreserveSig] int GetBufferSize(out uint pNumBufferFrames);
        [PreserveSig] int GetStreamLatency(out long phnsLatency);
        [PreserveSig] int GetCurrentPadding(out uint pNumPaddingFrames);
        [PreserveSig] int IsFormatSupported(int shareMode, IntPtr pFormat, out IntPtr ppClosestMatch);
        [PreserveSig] int GetMixFormat(out IntPtr ppDeviceFormat);
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROPERTYKEY { public Guid fmtid; public int pid; }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROPVARIANT { public short vt; public short r1, r2, r3; public IntPtr val; public IntPtr val2; }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    public struct WAVEFORMATEXTENSIBLE {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint nSamplesPerSec;
        public uint nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
        public ushort wValidBitsPerSample;
        public uint dwChannelMask;
        public Guid SubFormat;
    }

    public static string GetDefaultEndpointInfo(int dataFlow, int role) {
        var en = (IMMDeviceEnumerator)new MMDeviceEnumerator();
        IMMDevice dev;
        int hr = en.GetDefaultAudioEndpoint(dataFlow, role, out dev);
        if (hr != 0 || dev == null) return "(none)";
        string id; dev.GetId(out id);
        IPropertyStore st; dev.OpenPropertyStore(0, out st);
        var pkName = new PROPERTYKEY { fmtid = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), pid = 14 };
        PROPVARIANT pv; st.GetValue(ref pkName, out pv);
        string name = pv.val != IntPtr.Zero ? Marshal.PtrToStringUni(pv.val) : "(unknown)";
        return name + " | " + id;
    }

    public static uint GetMixFormatRate(string endpointId) {
        var en = (IMMDeviceEnumerator)new MMDeviceEnumerator();
        IMMDevice dev;
        int hr = en.GetDevice(endpointId, out dev);
        if (hr != 0 || dev == null) return 0;
        Guid iid = new Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");
        object obj;
        hr = dev.Activate(ref iid, 23, IntPtr.Zero, out obj);
        if (hr != 0 || obj == null) return 0;
        var ac = (IAudioClient)obj;
        IntPtr mixPtr;
        hr = ac.GetMixFormat(out mixPtr);
        if (hr != 0 || mixPtr == IntPtr.Zero) return 0;
        var mix = Marshal.PtrToStructure<WAVEFORMATEXTENSIBLE>(mixPtr);
        Marshal.FreeCoTaskMem(mixPtr);
        return mix.nSamplesPerSec;
    }

    public static int TestHardwareFormat(string endpointId, uint rate, ushort bits, ushort channels) {
        var en = (IMMDeviceEnumerator)new MMDeviceEnumerator();
        IMMDevice dev;
        int hr = en.GetDevice(endpointId, out dev);
        if (hr != 0 || dev == null) return hr;
        Guid iid = new Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");
        object obj;
        hr = dev.Activate(ref iid, 23, IntPtr.Zero, out obj);
        if (hr != 0 || obj == null) return hr;
        var ac = (IAudioClient)obj;

        ushort align = (ushort)(channels * (bits / 8));
        var fmt = new WAVEFORMATEXTENSIBLE {
            wFormatTag = 0xFFFE,
            nChannels = channels,
            nSamplesPerSec = rate,
            wBitsPerSample = bits,
            nBlockAlign = align,
            nAvgBytesPerSec = rate * align,
            cbSize = 22,
            wValidBitsPerSample = bits,
            dwChannelMask = (uint)(channels == 2 ? 3 : 1),
            SubFormat = new Guid("00000001-0000-0010-8000-00aa00389b71")
        };
        IntPtr pFmt = Marshal.AllocHGlobal(Marshal.SizeOf(fmt));
        try {
            Marshal.StructureToPtr(fmt, pFmt, false);
            IntPtr closest;
            return ac.IsFormatSupported(1, pFmt, out closest); // 1 = AUDCLNT_SHAREMODE_EXCLUSIVE
        } finally {
            Marshal.FreeHGlobal(pFmt);
        }
    }

    // --- Win32 for Yamaha Steinberg USB Control Panel ---
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumProc cb, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr hDlg, int id);
    [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr wParam, StringBuilder lParam);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    public static string SetYamahaSampleRate48kHz(uint targetPid) {
        IntPtr mainDlg = IntPtr.Zero;
        for (int retry = 0; retry < 25; retry++) {
            EnumWindows((h, l) => {
                uint pid; GetWindowThreadProcessId(h, out pid);
                if (pid == targetPid) {
                    var sbC = new StringBuilder(256); GetClassName(h, sbC, 256);
                    if (sbC.ToString() == "#32770") { mainDlg = h; return false; }
                }
                return true;
            }, IntPtr.Zero);
            if (mainDlg != IntPtr.Zero) break;
            Thread.Sleep(200);
        }
        if (mainDlg == IntPtr.Zero) return "ERROR: Yamaha Control Panel のウィンドウが見つかりませんでした。";

        IntPtr tab = GetDlgItem(mainDlg, 1000);
        if (tab == IntPtr.Zero) return "ERROR: タブコントロールが見つかりませんでした。";

        // Tab 0 (Yamaha AG03MK2) へ切り替え
        SendMessage(tab, 0x1330, (IntPtr)0, IntPtr.Zero); // TCM_SETCURFOCUS
        Thread.Sleep(300);

        IntPtr combo = IntPtr.Zero;
        EnumChildWindows(mainDlg, (ch, cl) => {
            if (GetDlgCtrlID(ch) == 1006) {
                var cc = new StringBuilder(256); GetClassName(ch, cc, 256);
                if (cc.ToString() == "ComboBox") { combo = ch; return false; }
            }
            return true;
        }, IntPtr.Zero);

        if (combo == IntPtr.Zero) return "ERROR: Sample Rate コンボボックスが見つかりませんでした。";
        if (!IsWindowEnabled(combo)) return "ERROR: Sample Rate の設定がグレーアウトしています（他のアプリを閉じて再実行してください）。";

        long cnt = SendMessage(combo, 0x0146, IntPtr.Zero, IntPtr.Zero).ToInt64();
        int idx48 = -1;
        for (int i = 0; i < cnt; i++) {
            var ib = new StringBuilder(256);
            SendMessage(combo, 0x0148, (IntPtr)i, ib);
            if (ib.ToString().Contains("48 kHz") || ib.ToString().Contains("48.0 kHz")) {
                idx48 = i;
                break;
            }
        }
        if (idx48 < 0) return "ERROR: 選択肢に 48 kHz が見つかりませんでした。";

        SendMessage(combo, 0x014E, (IntPtr)idx48, IntPtr.Zero); // CB_SETCURSEL
        IntPtr parentPage = GetParent(combo);
        IntPtr wParam = (IntPtr)((1 << 16) | (1006 & 0xFFFF)); // CBN_SELCHANGE
        SendMessage(parentPage, 0x0111, wParam, combo); // WM_COMMAND
        Thread.Sleep(500);

        IntPtr okBtn = GetDlgItem(mainDlg, 1);
        PostMessage(okBtn, 0x00F5, IntPtr.Zero, IntPtr.Zero); // BM_CLICK
        return "OK";
    }

    // --- 48kHz テストトーン WAV 生成 (メモリ上) ---
    public static byte[] BuildTestChimeWav48kHz() {
        const int sampleRate = 48000;
        const short channels = 2;
        const short bitsPerSample = 16;
        double[] freqs = new double[] { 523.25, 659.25 }; // C5 -> E5
        double noteSec = 0.16;
        int noteSamples = (int)(sampleRate * noteSec);
        int totalSamples = noteSamples * freqs.Length;
        int dataBytes = totalSamples * channels * (bitsPerSample / 8);

        using (var ms = new MemoryStream(44 + dataBytes))
        using (var bw = new BinaryWriter(ms)) {
            bw.Write(Encoding.ASCII.GetBytes("RIFF"));
            bw.Write(36 + dataBytes);
            bw.Write(Encoding.ASCII.GetBytes("WAVE"));
            bw.Write(Encoding.ASCII.GetBytes("fmt "));
            bw.Write(16);
            bw.Write((short)1); // PCM
            bw.Write(channels);
            bw.Write(sampleRate);
            bw.Write(sampleRate * channels * (bitsPerSample / 8));
            bw.Write((short)(channels * (bitsPerSample / 8)));
            bw.Write(bitsPerSample);
            bw.Write(Encoding.ASCII.GetBytes("data"));
            bw.Write(dataBytes);

            for (int n = 0; n < freqs.Length; n++) {
                double f = freqs[n];
                for (int i = 0; i < noteSamples; i++) {
                    double t = (double)i / sampleRate;
                    // 滑らかなフェードイン/フェードアウト（クリックノイズ防止）
                    double env = 1.0;
                    int fade = (int)(sampleRate * 0.02);
                    if (i < fade) env = (double)i / fade;
                    else if (i > noteSamples - fade) env = (double)(noteSamples - i) / fade;

                    double sample = Math.Sin(2.0 * Math.PI * f * t) * 0.14 * env;
                    short s16 = (short)(sample * short.MaxValue);
                    bw.Write(s16); // L
                    bw.Write(s16); // R
                }
            }
            return ms.ToArray();
        }
    }
}
'@

Add-Type -TypeDefinition $csharpCode
#endregion

function Get-ActiveAudioEndpoints {
    $result = @()
    foreach ($dir in @('Render', 'Capture')) {
        $flowPrefix = if ($dir -eq 'Render') { "{0.0.0.00000000}." } else { "{0.0.1.00000000}." }
        $base = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\$dir"
        Get-ChildItem $base -ErrorAction SilentlyContinue | ForEach-Object {
            $state = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).DeviceState
            if ($state -eq 1) {
                $props = Get-ItemProperty "$($_.PSPath)\Properties" -ErrorAction SilentlyContinue
                $name = $props.'{a45c254e-df1c-4efd-8020-67d146a850e0},2'
                $desc = $props.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'
                $fmt  = $props.'{f19f064d-082c-4e27-bc73-6882a1bb8e4c},0'
                $regRate = if ($fmt -and $fmt.Length -ge 16) { [BitConverter]::ToUInt32($fmt, 12) } else { 0 }
                $bits    = if ($fmt -and $fmt.Length -ge 24) { [BitConverter]::ToUInt16($fmt, 22) } else { 0 }
                $ch      = if ($fmt -and $fmt.Length -ge 12) { [BitConverter]::ToUInt16($fmt, 10) } else { 0 }
                $epId    = "$flowPrefix$($_.PSChildName)"
                $mixRate = [Ag03AudioTool]::GetMixFormatRate($epId)
                $result += [PSCustomObject]@{
                    Direction  = $dir
                    Name       = "$name ($desc)"
                    Desc       = $desc
                    EndpointId = $epId
                    RegRateHz  = $regRate
                    MixRateHz  = $mixRate
                    Bits       = $bits
                    Channels   = $ch
                }
            }
        }
    }
    return $result
}

function Show-Ag03Status($endpoints) {
    $ag = $endpoints | Where-Object { $_.Desc -match "AG03" }
    if (-not $ag) {
        Write-Host "  [NG] Yamaha AG03MK2 が見つかりません（USB接続を確認してください）。" -ForegroundColor Red
        return $null
    }
    foreach ($d in $ag) {
        $dirJp = if ($d.Direction -eq 'Render') { "再生" } else { "録音" }
        $isOk = ($d.RegRateHz -eq $TargetRate -and $d.MixRateHz -eq $TargetRate)
        $color = if ($isOk) { "Green" } else { "Yellow" }
        $tag = if ($isOk) { "OK" } else { "要変更" }
        Write-Host ("  [{0}] {1}: {2} | 設定={3} Hz / 動作={4} Hz ({5}-bit, {6}ch)" -f $tag, $dirJp, $d.Name, $d.RegRateHz, $d.MixRateHz, $d.Bits, $d.Channels) -ForegroundColor $color
    }
    return $ag
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  Yamaha AG03MK2 48,000 Hz チェック ＆ 自動設定・テスト" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""

# ------------------------------------------------------------
# [1/4] 変更前のヘルツ確認
# ------------------------------------------------------------
Write-Host "[1/4] 変更前のサンプリングレート確認..." -ForegroundColor White
$beforeAll = Get-ActiveAudioEndpoints
$beforeAg  = Show-Ag03Status $beforeAll
if (-not $beforeAg) {
    exit 1
}

$renderBefore  = $beforeAg | Where-Object { $_.Direction -eq 'Render' } | Select-Object -First 1
$captureBefore = $beforeAg | Where-Object { $_.Direction -eq 'Capture' } | Select-Object -First 1

$needsChange = $false
if (-not $renderBefore -or $renderBefore.RegRateHz -ne $TargetRate -or $renderBefore.MixRateHz -ne $TargetRate) {
    $needsChange = $true
}
if (-not $captureBefore -or $captureBefore.RegRateHz -ne $TargetRate -or $captureBefore.MixRateHz -ne $TargetRate) {
    $needsChange = $true
}
Write-Host ""

# ------------------------------------------------------------
# [2/4] 判定 ＆ 必要時のみ 48,000 Hz へ変更
# ------------------------------------------------------------
Write-Host "[2/4] サンプリングレート変更判定..." -ForegroundColor White
if (-not $needsChange) {
    Write-Host "  -> すでに再生・録音とも 48,000 Hz です。変更はスキップします。" -ForegroundColor Green
} else {
    Write-Host "  -> 48,000 Hz ではないため、Yamaha Steinberg USB Driver を 48 kHz に変更します..." -ForegroundColor Yellow
    if (-not (Test-Path $YsusbCpPath)) {
        Write-Host "  [NG] $YsusbCpPath が見つかりません。" -ForegroundColor Red
        exit 1
    }

    # 既存の ysusb_cp が開いていれば一旦閉じる
    Get-Process ysusb_cp -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300

    $proc = Start-Process -FilePath $YsusbCpPath -PassThru
    $res = [Ag03AudioTool]::SetYamahaSampleRate48kHz([uint32]$proc.Id)
    if ($res -ne "OK") {
        Write-Host "  [NG] $res" -ForegroundColor Red
        if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -ErrorAction SilentlyContinue }
        exit 1
    }

    Write-Host "  -> 48 kHz を適用しました。デバイス再認識を待機中..." -ForegroundColor Yellow
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 8) {
        Start-Sleep -Milliseconds 500
        $chk = (Get-ActiveAudioEndpoints) | Where-Object { $_.Desc -match "AG03" }
        $r = $chk | Where-Object { $_.Direction -eq 'Render' } | Select-Object -First 1
        $c = $chk | Where-Object { $_.Direction -eq 'Capture' } | Select-Object -First 1
        if ($r -and $c -and $r.RegRateHz -eq $TargetRate -and $c.RegRateHz -eq $TargetRate) {
            break
        }
    }
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -ErrorAction SilentlyContinue }
}
Write-Host ""

# ------------------------------------------------------------
# [3/4] 変更後のヘルツ確認
# ------------------------------------------------------------
Write-Host "[3/4] 変更後のサンプリングレート確認..." -ForegroundColor White
$afterAll = Get-ActiveAudioEndpoints
$afterAg  = Show-Ag03Status $afterAll
if (-not $afterAg) {
    exit 1
}

$renderAfter  = $afterAg | Where-Object { $_.Direction -eq 'Render' } | Select-Object -First 1
$captureAfter = $afterAg | Where-Object { $_.Direction -eq 'Capture' } | Select-Object -First 1

$rateOk = ($renderAfter -and $captureAfter `
    -and $renderAfter.RegRateHz -eq $TargetRate -and $renderAfter.MixRateHz -eq $TargetRate `
    -and $captureAfter.RegRateHz -eq $TargetRate -and $captureAfter.MixRateHz -eq $TargetRate)

$otherMismatch = $afterAll | Where-Object { $_.Desc -notmatch "AG03" -and $_.RegRateHz -ne $TargetRate -and $_.RegRateHz -ne 0 }
if ($otherMismatch) {
    Write-Host "  [警告] AG03MK2 以外のデバイスに 48,000 Hz 以外があります:" -ForegroundColor Yellow
    foreach ($m in $otherMismatch) {
        Write-Host ("         - {0}: {1} ({2} Hz)" -f $m.Direction, $m.Name, $m.RegRateHz) -ForegroundColor Yellow
    }
} else {
    Write-Host "  [OK] PC内の全アクティブオーディオデバイスが 48,000 Hz で統一されています。" -ForegroundColor Green
}
Write-Host ""

# ------------------------------------------------------------
# [4/4] ヘルツ確認後のテスト
# ------------------------------------------------------------
Write-Host "[4/4] オーディオ動作テストを実行中..." -ForegroundColor White
$allPassed = $rateOk

# テスト1: ハードウェア 48kHz 24bit 2ch サポート検証
$hrRender  = [Ag03AudioTool]::TestHardwareFormat($renderAfter.EndpointId, 48000, 24, 2)
$hrCapture = [Ag03AudioTool]::TestHardwareFormat($captureAfter.EndpointId, 48000, 24, 2)
if ($hrRender -eq 0 -and $hrCapture -eq 0) {
    Write-Host "  [PASS] テスト1 (ハードウェア48kHz/24bit検証): 再生=OK / 録音=OK" -ForegroundColor Green
} else {
    Write-Host ("  [FAIL] テスト1 (ハードウェア48kHz/24bit検証): 再生=0x{0:X8} / 録音=0x{1:X8}" -f $hrRender, $hrCapture) -ForegroundColor Red
    $allPassed = $false
}

# テスト2: Windows 既定デバイス確認
$defRender  = [Ag03AudioTool]::GetDefaultEndpointInfo(0, 0)
$defCapture = [Ag03AudioTool]::GetDefaultEndpointInfo(1, 0)
$defRenderOk = ($defRender -match "AG03")
Write-Host ("  [{0}] テスト2 (既定再生デバイス): {1}" -f $(if ($defRenderOk) { "PASS" } else { "WARN" }), ($defRender -split ' \| ')[0]) -ForegroundColor $(if ($defRenderOk) { "Green" } else { "Yellow" })
Write-Host ("  [INFO] テスト2 (既定録音デバイス): {0}" -f ($defCapture -split ' \| ')[0]) -ForegroundColor Gray

# テスト3: 48,000 Hz テスト音声の実際の再生テスト
if (-not $NoSound) {
    try {
        $wavBytes = [Ag03AudioTool]::BuildTestChimeWav48kHz()
        $ms = New-Object System.IO.MemoryStream(,$wavBytes)
        $player = New-Object System.Media.SoundPlayer($ms)
        $player.Load()
        Write-Host "  -> 48,000 Hz 確認音を再生します（ポロン♪）..." -ForegroundColor Cyan
        $player.PlaySync()
        $player.Dispose()
        $ms.Dispose()
        Write-Host "  [PASS] テスト3 (48,000 Hz 音声再生テスト): 正常終了（音飛びがないか確認してください）" -ForegroundColor Green
    } catch {
        Write-Host ("  [FAIL] テスト3 (48,000 Hz 音声再生テスト): " + $_.Exception.Message) -ForegroundColor Red
        $allPassed = $false
    }
} else {
    Write-Host "  [SKIP] テスト3 (48,000 Hz 音声再生テスト): --NoSound 指定のためスキップ" -ForegroundColor Gray
}

# テスト4: Wave Link が起動していれば直近15秒の UNDERRUN をチェック
$wlProc = Get-Process Elgato.WaveLink -ErrorAction SilentlyContinue
if ($wlProc) {
    $wlLogDir = "$env:LOCALAPPDATA\Packages\Elgato.WaveLink_g54w8ztgkx496\LocalState\Logs"
    $latestWlLog = Get-ChildItem "$wlLogDir\ElgatoWaveLink_*.log" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($latestWlLog) {
        $threshold = (Get-Date).AddSeconds(-15)
        $recentUnderruns = 0
        Get-Content $latestWlLog.FullName -Tail 100 -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_ -match "^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}[+-]\d{4}).*UNDERRUN") {
                try {
                    $ts = [DateTimeOffset]::Parse($Matches[1]).LocalDateTime
                    if ($ts -ge $threshold) { $recentUnderruns++ }
                } catch {}
            }
        }
        if ($recentUnderruns -eq 0) {
            Write-Host "  [PASS] テスト4 (Wave Link 音切れ監視): 直近15秒の UNDERRUN = 0回" -ForegroundColor Green
        } else {
            Write-Host "  [FAIL] テスト4 (Wave Link 音切れ監視): 直近15秒に UNDERRUN が $recentUnderruns 回発生" -ForegroundColor Red
            $allPassed = $false
        }
    }
} else {
    Write-Host "  [INFO] テスト4 (Wave Link 音切れ監視): Wave Link は現在停止中" -ForegroundColor Gray
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
if ($allPassed) {
    Write-Host "  総合結果: PASS（AG03MK2 は 48,000 Hz で正常に動作しています）" -ForegroundColor Green
    Write-Host "============================================================" -ForegroundColor Cyan
    exit 0
} else {
    Write-Host "  総合結果: FAIL（上記の [FAIL] / [NG] 項目を確認してください）" -ForegroundColor Red
    Write-Host "============================================================" -ForegroundColor Cyan
    exit 1
}
