param(
    [int]$Port = 5000,
    [int]$DeviceIndex = -1,
    [string]$Serial = "",
    [switch]$ListDevices,
    [switch]$SkipAdbReverse
)

$ErrorActionPreference = "Stop"

$csharpCode = @"
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Threading;

public static class PcMicTcpStreamer
{
    private const uint WAVE_MAPPER = 0xFFFFFFFF;
    private const uint CALLBACK_EVENT = 0x00050000;
    private const ushort WAVE_FORMAT_PCM = 1;
    private const uint WHDR_DONE = 0x00000001;
    private const int BUFFER_COUNT = 6;
    private const int BUFFER_BYTES = 1600; // 50 ms de PCM 16-bit, 16 kHz, Mono

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    private struct WAVEFORMATEX
    {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint nSamplesPerSec;
        public uint nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WAVEHDR
    {
        public IntPtr lpData;
        public uint dwBufferLength;
        public uint dwBytesRecorded;
        public IntPtr dwUser;
        public uint dwFlags;
        public uint dwLoops;
        public IntPtr lpNext;
        public IntPtr reserved;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WAVEINCAPS
    {
        public ushort wMid;
        public ushort wPid;
        public uint vDriverVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string szPname;
        public uint dwFormats;
        public ushort wChannels;
        public ushort wReserved1;
    }

    [DllImport("winmm.dll", SetLastError = true)]
    private static extern uint waveInGetNumDevs();

    [DllImport("winmm.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern uint waveInGetDevCaps(UIntPtr uDeviceID, out WAVEINCAPS pwic, uint cbwic);

    [DllImport("winmm.dll", SetLastError = true)]
    private static extern uint waveInOpen(
        out IntPtr lphWaveIn,
        uint uDeviceID,
        ref WAVEFORMATEX lpFormat,
        IntPtr dwCallback,
        IntPtr dwInstance,
        uint dwFlags);

    [DllImport("winmm.dll", SetLastError = true)]
    private static extern uint waveInPrepareHeader(IntPtr hWaveIn, IntPtr lpWaveInHdr, uint uSize);

    [DllImport("winmm.dll", SetLastError = true)]
    private static extern uint waveInUnprepareHeader(IntPtr hWaveIn, IntPtr lpWaveInHdr, uint uSize);

    [DllImport("winmm.dll", SetLastError = true)]
    private static extern uint waveInAddBuffer(IntPtr hWaveIn, IntPtr lpWaveInHdr, uint uSize);

    [DllImport("winmm.dll", SetLastError = true)]
    private static extern uint waveInStart(IntPtr hWaveIn);

    [DllImport("winmm.dll", SetLastError = true)]
    private static extern uint waveInStop(IntPtr hWaveIn);

    [DllImport("winmm.dll", SetLastError = true)]
    private static extern uint waveInReset(IntPtr hWaveIn);

    [DllImport("winmm.dll", SetLastError = true)]
    private static extern uint waveInClose(IntPtr hWaveIn);

    public static string[] ListInputDevices()
    {
        uint count = waveInGetNumDevs();
        var devices = new string[count];
        for (uint i = 0; i < count; i++)
        {
            WAVEINCAPS caps;
            uint res = waveInGetDevCaps((UIntPtr)i, out caps, (uint)Marshal.SizeOf(typeof(WAVEINCAPS)));
            devices[i] = res == 0 ? ("[" + i + "] " + caps.szPname) : ("[" + i + "] (error " + res + ")");
        }
        return devices;
    }

    public static void Serve(int port, int deviceIndex)
    {
        uint deviceId = deviceIndex < 0 ? WAVE_MAPPER : (uint)deviceIndex;
        var listener = new TcpListener(IPAddress.Loopback, port);
        listener.Start();

        Console.WriteLine("Escuchando en 127.0.0.1:" + port + " (PCM 16-bit, 16 kHz, Mono).");
        Console.WriteLine("Presiona 'Hablar' en el celular. Ctrl+C para salir.");

        try
        {
            while (true)
            {
                using (TcpClient client = listener.AcceptTcpClient())
                {
                    client.NoDelay = true;
                    Console.WriteLine("\n[" + DateTime.Now.ToString("HH:mm:ss") + "] App conectada. Transmitiendo microfono de la PC...");
                    StreamMicToClient(client, deviceId);
                    Console.WriteLine("[" + DateTime.Now.ToString("HH:mm:ss") + "] Sesion terminada. Esperando nueva conexion...");
                }
            }
        }
        finally
        {
            listener.Stop();
        }
    }

    private static void StreamMicToClient(TcpClient client, uint deviceId)
    {
        var format = new WAVEFORMATEX
        {
            wFormatTag = WAVE_FORMAT_PCM,
            nChannels = 1,
            nSamplesPerSec = 16000,
            nAvgBytesPerSec = 32000,
            nBlockAlign = 2,
            wBitsPerSample = 16,
            cbSize = 0
        };

        IntPtr hWaveIn = IntPtr.Zero;
        uint hdrSize = (uint)Marshal.SizeOf(typeof(WAVEHDR));
        var buffers = new byte[BUFFER_COUNT][];
        var pinnedBuffers = new GCHandle[BUFFER_COUNT];
        var headerPtrs = new IntPtr[BUFFER_COUNT];

        using (var waitEvent = new AutoResetEvent(false))
        using (NetworkStream stream = client.GetStream())
        {
            try
            {
                uint openRes = waveInOpen(
                    out hWaveIn,
                    deviceId,
                    ref format,
                    waitEvent.SafeWaitHandle.DangerousGetHandle(),
                    IntPtr.Zero,
                    CALLBACK_EVENT);

                if (openRes != 0)
                {
                    Console.WriteLine("Error abriendo el microfono (waveInOpen codigo " + openRes + ").");
                    return;
                }

                for (int i = 0; i < BUFFER_COUNT; i++)
                {
                    buffers[i] = new byte[BUFFER_BYTES];
                    pinnedBuffers[i] = GCHandle.Alloc(buffers[i], GCHandleType.Pinned);
                    headerPtrs[i] = Marshal.AllocHGlobal((int)hdrSize);

                    var hdr = new WAVEHDR
                    {
                        lpData = pinnedBuffers[i].AddrOfPinnedObject(),
                        dwBufferLength = (uint)BUFFER_BYTES,
                        dwBytesRecorded = 0,
                        dwUser = IntPtr.Zero,
                        dwFlags = 0,
                        dwLoops = 0,
                        lpNext = IntPtr.Zero,
                        reserved = IntPtr.Zero
                    };
                    Marshal.StructureToPtr(hdr, headerPtrs[i], false);

                    uint prepRes = waveInPrepareHeader(hWaveIn, headerPtrs[i], hdrSize);
                    if (prepRes != 0) throw new InvalidOperationException("waveInPrepareHeader fallo: " + prepRes);

                    uint addRes = waveInAddBuffer(hWaveIn, headerPtrs[i], hdrSize);
                    if (addRes != 0) throw new InvalidOperationException("waveInAddBuffer fallo: " + addRes);
                }

                uint startRes = waveInStart(hWaveIn);
                if (startRes != 0) throw new InvalidOperationException("waveInStart fallo: " + startRes);

                bool connected = true;
                while (connected)
                {
                    waitEvent.WaitOne(100);

                    if (client.Client.Poll(0, SelectMode.SelectRead) && client.Client.Available == 0)
                    {
                        break;
                    }

                    for (int i = 0; i < BUFFER_COUNT; i++)
                    {
                        var hdr = (WAVEHDR)Marshal.PtrToStructure(headerPtrs[i], typeof(WAVEHDR));
                        if ((hdr.dwFlags & WHDR_DONE) != 0)
                        {
                            int recorded = (int)hdr.dwBytesRecorded;
                            if (recorded > 0)
                            {
                                try
                                {
                                    stream.Write(buffers[i], 0, recorded);
                                    stream.Flush();
                                }
                                catch (IOException)
                                {
                                    connected = false;
                                    break;
                                }
                                catch (SocketException)
                                {
                                    connected = false;
                                    break;
                                }
                            }

                            hdr.dwFlags &= ~WHDR_DONE;
                            hdr.dwBytesRecorded = 0;
                            Marshal.StructureToPtr(hdr, headerPtrs[i], false);
                            waveInAddBuffer(hWaveIn, headerPtrs[i], hdrSize);
                        }
                    }
                }
            }
            finally
            {
                if (hWaveIn != IntPtr.Zero)
                {
                    waveInStop(hWaveIn);
                    waveInReset(hWaveIn);
                    for (int i = 0; i < BUFFER_COUNT; i++)
                    {
                        if (headerPtrs[i] != IntPtr.Zero)
                        {
                            waveInUnprepareHeader(hWaveIn, headerPtrs[i], hdrSize);
                            Marshal.FreeHGlobal(headerPtrs[i]);
                        }
                        if (pinnedBuffers[i].IsAllocated)
                        {
                            pinnedBuffers[i].Free();
                        }
                    }
                    waveInClose(hWaveIn);
                }
            }
        }
    }
}
"@

if (-not ("PcMicTcpStreamer" -as [type])) {
    Add-Type -TypeDefinition $csharpCode -Language CSharp
}

if ($ListDevices) {
    $devices = [PcMicTcpStreamer]::ListInputDevices()
    if ($devices.Length -eq 0) {
        Write-Host "No se detectaron microfonos en Windows."
    } else {
        Write-Host "Microfonos disponibles en Windows:"
        $devices | ForEach-Object { Write-Host "  $_" }
    }
    exit 0
}

if (-not $SkipAdbReverse) {
    $adbArgs = @()
    if ($Serial -ne "") {
        $adbArgs += @("-s", $Serial)
    }
    $adbArgs += @("reverse", "tcp:$Port", "tcp:$Port")

    Write-Host "Configurando tunel ADB: adb $($adbArgs -join ' ')"
    & adb @adbArgs
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "No se pudo ejecutar 'adb reverse'. Verifica que el dispositivo remoto este conectado ('adb devices')."
        exit $LASTEXITCODE
    }
}

[PcMicTcpStreamer]::Serve($Port, $DeviceIndex)
