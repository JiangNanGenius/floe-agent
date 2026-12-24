// SPDX-License-Identifier: MPL-2.0
using Avalonia.Automation;
using Avalonia.Controls.Templates;
using Avalonia.Media.Imaging;
using System.Diagnostics;
using System.Runtime.InteropServices;

namespace Floe.Windows;

internal sealed partial class Workbench
{
    private HolidayMark? welcomeMark;
    private bool? holidayPreview;
    private DesktopTheme? playedTheme;
    private Atmosphere atmosphere=new();
    private string? ambientPreview;
    private Control? greeting;
    private event Action? motionChanged;

#if DEBUG
    private Func<DateTime>? holidayTime;
    private bool holidayMotion;
#endif

    private sealed class HolidayMark : Grid
    {
        private readonly Workbench owner;
        private readonly DispatcherTimer calendar = new(), animation = new() { Interval = TimeSpan.FromMilliseconds(16) };
        private readonly Stopwatch elapsed = new();
        private readonly RotateTransform swing = new();
        private readonly ScaleTransform bounce = new(1,1);
        private readonly TranslateTransform drift = new();
        private readonly Canvas layer = new() { IsHitTestVisible = false, ClipToBounds = false };
        private readonly Image ornament;
        private bool attached, displayed, listening;
        private DesktopTheme current = DesktopTheme.Floe;
        private DateOnly? checkedDay;
        private readonly Grid host;
        private bool CanAnimate => current.Motion!="none" &&
            (current.Holiday!=null || current.Badge!=null || current.Layers is {Length:>0} || current.Ribbon!=null);
        internal int? Index { get; private set; }
        internal Button? Replay { get; private set; }
#if DEBUG
        internal double Angle => swing.Angle;
        internal double Scale => bounce.ScaleX;
        internal double Rise => drift.Y;
        internal bool Playing => animation.IsEnabled;
        internal bool Scheduled => calendar.IsEnabled;
        internal void TestDeactivate() => Suspend(owner,EventArgs.Empty);
#endif

        [DllImport("user32.dll", EntryPoint="SystemParametersInfoW", ExactSpelling=true)]
        private static extern bool ReadWindowsSetting(uint action, uint size, out int enabled, uint flags);

        [StructLayout(LayoutKind.Sequential)]
        private struct LocalClock
        {
            public ushort Year, Month, Weekday, Day, Hour, Minute, Second, Millisecond;
        }

        [DllImport("kernel32.dll", ExactSpelling=true)]
        private static extern void GetLocalTime(out LocalClock value);

        private DateTime LocalNow()
        {
#if DEBUG
            if (Program.Smoke && owner.holidayTime != null) return owner.holidayTime();
#endif
            if (!OperatingSystem.IsWindows()) return DateTime.Now;
            // Use the OS wall clock even if the runtime cached the previous timezone.
            GetLocalTime(out var d);
            return new(d.Year,d.Month,d.Day,d.Hour,d.Minute,d.Second,d.Millisecond);
        }

        internal bool MotionAllowed()
        {
#if DEBUG
            if (Program.Smoke) return owner.holidayMotion;
#endif
            const uint getClientAreaAnimation = 0x1042;
            return OperatingSystem.IsWindows() && ReadWindowsSetting(getClientAreaAnimation,0,out int on,0) && on!=0;
        }

        private static readonly Lazy<Bitmap?> Sheet = new(() =>
        {
            try
            {
                using var stream = HolidayCalendar.Open("ornaments.png");
                if (stream.Length is < 24 or > 4194304) return null;
                Span<byte> header = stackalloc byte[24];
                stream.ReadExactly(header);
                if (!header[16..24].SequenceEqual(new byte[]{0,0,2,128,0,0,2,128})) return null;
                stream.Position=0;
                var atlas = new Bitmap(stream);
                if (atlas.PixelSize==new PixelSize(640,640)) return atlas;
                atlas.Dispose();
            }
            catch (Exception error) when (error is not OutOfMemoryException) { }
            return null;
        });

        internal HolidayMark(Workbench owner)
        {
            this.owner = owner;
            host = owner.shell;
            Width = Height = 52;
            ClipToBounds = false;
            Children.Add(new Image { Source = Mark.Value, Width = 52, Height = 52, IsHitTestVisible=false });
            ornament = new Image { Width=24, Height=24, RenderTransform=swing,
                RenderTransformOrigin=new RelativePoint(0.5,0.23,RelativeUnit.Relative) };
            Canvas.SetLeft(ornament,32);
            Canvas.SetTop(ornament,-4);
            layer.Children.Add(ornament);
            Children.Add(layer);
            animation.Tick += (_,_) => Frame();
            calendar.Tick += (_,_) => RefreshDay();
            host.AttachedToVisualTree += (_,_) => Attach();
            host.DetachedFromVisualTree += (_,_) => Detach();
            host.LayoutUpdated += (_,_) =>
            {
                if (attached && VisibleHome()!=displayed) RefreshDay();
            };
        }

        private bool VisibleHost() => attached && !owner.Exiting && owner.welcomeMark == this &&
            owner.IsVisible && owner.WindowState!=WindowState.Minimized && host.IsEffectivelyVisible;

        private bool VisibleHome() => VisibleHost() && owner.HomeVisible &&
            IsEffectivelyVisible && Bounds.Width>=52 && Bounds.Height>=52;

        private void Attach()
        {
            if (attached) return;
            attached=true;
            owner.Activated+=Update;
            owner.Deactivated+=Suspend;
            owner.PropertyChanged+=WindowChanged;
            if (OperatingSystem.IsWindows())
            {
                Win32Properties.AddWndProcHookCallback(owner,OnWindowsMessage);
                listening=true;
            }
            Dispatcher.UIThread.Post(RefreshDay,DispatcherPriority.Loaded);
        }

        private void Detach()
        {
            attached=false;
            owner.Activated-=Update;
            owner.Deactivated-=Suspend;
            owner.PropertyChanged-=WindowChanged;
            if (listening) Win32Properties.RemoveWndProcHookCallback(owner,OnWindowsMessage);
            listening=false;
            if (owner.welcomeMark==this) { owner.atmosphere.Pause(); owner.welcomeMark=null; }
            ClearMark();
        }

        private nint OnWindowsMessage(nint hwnd,uint message,nint wparam,nint lparam,ref bool handled)
        {
            // WM_SETTINGCHANGE, WM_TIMECHANGE, WM_POWERBROADCAST.
            if (message is 0x001A or 0x001E or 0x0218) Dispatcher.UIThread.Post(() =>
            {
                if (!attached) return;
                RefreshDay();
                owner.motionChanged?.Invoke();
            });
            return 0;
        }

        private void WindowChanged(object? sender,AvaloniaPropertyChangedEventArgs e)
        {
            if (e.Property==IsVisibleProperty || e.Property==WindowStateProperty)
                Dispatcher.UIThread.Post(RefreshDay);
        }

        private void Suspend(object? sender,EventArgs e)
        {
            Stop();
            if (owner.welcomeMark==this) owner.atmosphere.Pause();
        }

        private void Update(object? sender, EventArgs e) =>
            Dispatcher.UIThread.Post(RefreshDay,DispatcherPriority.Loaded);

        private void ClearMark()
        {
            calendar.Stop();
            Stop();
            if (Replay!=null) Children.Remove(Replay);
            Replay=null;
            ornament.Source=null;
            Index=null;
            current=DesktopTheme.Floe;
            if (owner.welcomeMark==this)
            {
                owner.atmosphere.Pause();
                if (owner.visibleTheme!=current) owner.PaintChrome(current);
            }
        }

        internal void RefreshDay()
        {
            calendar.Stop();
            displayed=VisibleHome();
            if (!VisibleHost()) { ClearMark(); return; }
#if DEBUG
            if (Program.Smoke && owner.holidayTime==null) { ClearMark(); return; }
#endif
            try
            {
                bool automatic=owner.holidayPreview ?? owner.prefs.HolidayEffects;
                var now=LocalNow();
                var day=DateOnly.FromDateTime(now);
                var next=ThemeCatalog.BuiltIn.Value.Resolve(day,automatic,owner.DailyTheme);
                if (next.Holiday!=null && Sheet.Value==null) next=DesktopTheme.Floe;
                if (current!=next)
                {
                    Stop();
                    if (Replay!=null) Children.Remove(Replay);
                    Replay=null;
                    current=next;
                    Index=next.Holiday;
                    owner.PaintChrome(next);
                }
                if (automatic)
                {
                    calendar.Interval=TimeSpan.FromDays(1)-now.TimeOfDay+TimeSpan.FromMilliseconds(100);
                    calendar.Start();
                }
                if (displayed)
                {
                    ornament.Source=Index is int index
                        ? new CroppedBitmap { Source=Sheet.Value, SourceRect=new PixelRect((index%5)*128,(index/5)*128,128,128) }
                        : current.Badge;
                    ornament.RenderTransform = current.Motion switch
                    {
                        "pulse" => bounce,
                        "drift" => drift,
                        _ => swing
                    };
                    ornament.RenderTransformOrigin = new RelativePoint(0.5,current.Motion=="pulse"?0.5:0.23,RelativeUnit.Relative);
                }
                else ornament.Source=null;
                bool motion=MotionAllowed();
                bool animate=CanAnimate && motion;
                if (motion && (owner.IsActive || Program.Smoke) && !owner.OwnedWindows.Any())
                    owner.atmosphere.Play(current,owner.ambientPreview ?? owner.prefs.AmbientEffects,owner.Dark);
                else owner.atmosphere.Pause();
                if (!displayed || !animate)
                {
                    if (Replay!=null) Children.Remove(Replay);
                    Replay=null;
                    if (!animate) { Stop(); return; }
                }
                if (displayed && Replay==null)
                {
                    var button = new Button { Focusable=false, IsTabStop=false, Width=52, Height=52,
                        Template=new FuncControlTemplate<Button>((_,_)=>new Border { Background=Brushes.Transparent }) };
                    AutomationProperties.SetName(button,Index!=null ? owner.T("重播节日彩蛋","Replay holiday effect") : owner.T("重播主题动效","Replay theme animation"));
                    button.Click += (_,_) =>
                    {
                        if (button!=Replay || !VisibleHome()) return;
                        RefreshDay();
                        if (button==Replay) Play();
                    };
                    Children.Add(button);
                    Replay=button;
                }
                if ((!owner.IsActive && !Program.Smoke) || owner.OwnedWindows.Any() || owner.holidayPreview!=null)
                { Stop(); return; }
                if (Index!=null)
                {
                    if (checkedDay!=day && owner.db.ClaimHoliday(day)) Play();
                    checkedDay=day;
                }
                else if (owner.playedTheme!=next) { owner.playedTheme=next; Play(); }
            }
            catch (Exception error) when (error is not OutOfMemoryException) { ClearMark(); }
        }

        private void Play()
        {
            elapsed.Restart();
            animation.Start();
        }

        private void Stop()
        {
            animation.Stop();
            elapsed.Reset();
            swing.Angle=0;
            bounce.ScaleX=bounce.ScaleY=1;
            drift.Y=0;
            if (owner.welcomeMark==this) owner.sceneFrame?.Invoke(1);
        }

        private void Frame()
        {
            double t=elapsed.Elapsed.TotalMilliseconds/current.Duration;
            if (t>=1 || !VisibleHost()) { Stop(); return; }
            owner.sceneFrame?.Invoke(t);
            if (!displayed) return;
            if (ornament.RenderTransform == bounce)
                bounce.ScaleX=bounce.ScaleY=1+0.14*Math.Sin(t*3*Math.PI)*(1-t)*(1-t);
            else if (ornament.RenderTransform == drift)
                drift.Y=-2.4*Math.Pow(Math.Sin(t*Math.PI),2);
            else swing.Angle=16*Math.Sin(t*4*Math.PI)*(1-t)*(1-t);
        }
    }
}
