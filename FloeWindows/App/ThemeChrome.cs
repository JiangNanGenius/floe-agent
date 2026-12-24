// SPDX-License-Identifier: MPL-2.0
namespace Floe.Windows;

// Window-local brushes only. Semantic colors in messages, permission cards,
// documents and the canvas are deliberately independent of these brushes.
internal sealed partial class Workbench
{
    private readonly SolidColorBrush navFill=new(), navInk=new(), navLabel=new(),
        navSelected=new(), composerEdge=new(), composerFocus=new(), bubbleFill=new(),
        navSurface=new(), settingsSurface=new(), composerFill=new();
    private DesktopTheme visibleTheme=DesktopTheme.Floe;
    private event Action? themeChanged;
    private event Action<double>? sceneFrame;
    private DesktopTheme? dailyPreview;
    private ThemePackage[]? localThemes;
    private ThemePackage[] Installed => localThemes ??= db.LocalThemes().ToArray();
    private DesktopTheme DailyTheme => dailyPreview ?? ThemeCatalog.BuiltIn.Value.Select(prefs.DailyTheme,Installed);

    private void PaintChrome(DesktopTheme theme)
    {
        static Color Solid(IBrush source)=>((ISolidColorBrush)source).Color;
        bool plain=theme==DesktopTheme.Floe;
        var emphasis=Dark ? theme.Dark:theme.Light;
        visibleTheme=theme;
        navFill.Color=plain ? Solid(Blue) : emphasis;
        navLabel.Color=plain || !Dark ? Colors.White : Color.Parse("#14161A");
        navInk.Color=plain ? Solid(Accent) : emphasis;
        navSelected.Color=plain ? Solid(Tint) : Color.FromArgb((byte)(theme.Outline?12:33),emphasis.R,emphasis.G,emphasis.B);
        static Color Mix(Color basis,Color accent,double weight)
        {
            byte Blend(byte b,byte c)=>(byte)Math.Round(b*(1-weight)+c*weight);
            return Color.FromRgb(Blend(basis.R,accent.R),Blend(basis.G,accent.G),Blend(basis.B,accent.B));
        }
        var neutral=Solid(Edge);
        var wash=Mix(theme.Primary,theme.Secondary,0.23);
        navSurface.Color=Mix(Solid(PanelColor),wash,plain?0:Dark?0.08:0.05);
        settingsSurface.Color=Mix(Solid(Dark ? GroupColor:Brush.Parse("#E7EAF0")),wash,plain?0:0.07);
        bubbleFill.Color=plain?Solid(Tint):Mix(Solid(Surface),wash,Dark?0.20:0.12);
        composerFill.Color=Mix(Solid(Surface),wash,plain?0:theme.Outline?0.01:Dark?0.075:0.035);
        composerEdge.Color=plain?neutral:Mix(neutral,emphasis,theme.Outline?0.42:0.16);
        composerFocus.Color=plain?Solid(Accent):Mix(neutral,emphasis,theme.Outline?0.63:0.36);
        themeChanged?.Invoke();
    }

    private void FollowChrome(Control view, Action update)
    {
        view.AttachedToVisualTree+=(_,_)=> { themeChanged+=update; update(); };
        view.DetachedFromVisualTree+=(_,_)=>themeChanged-=update;
    }

    private void StyleComposer(Border frame,TextBox editor,double radius)
    {
        void Paint()
        {
            var theme=visibleTheme;
            if (theme!=DesktopTheme.Floe)
            {
                editor.Resources["TextControlPlaceholderForeground"]=Dark?Brushes.White:Brush.Parse("#172335");
                editor.Resources["TextControlPlaceholderForegroundFocused"]=Dark?Brushes.White:Brush.Parse("#172335");
                editor.Resources["TextControlPlaceholderForegroundPointerOver"]=Dark?Brushes.White:Brush.Parse("#172335");
            }
            else
            {
                editor.Resources.Remove("TextControlPlaceholderForeground");
                editor.Resources.Remove("TextControlPlaceholderForegroundFocused");
                editor.Resources.Remove("TextControlPlaceholderForegroundPointerOver");
            }
            frame.CornerRadius=new(theme.Compact?9:radius);
            frame.BorderBrush=editor.IsFocused ? composerFocus:composerEdge;
            frame.Background=editor.Background=theme==DesktopTheme.Floe && radius==18 ? GroupColor:composerFill;
            frame.BoxShadow=editor.IsFocused && (theme.Glow || theme.Holiday!=null) ?
                new BoxShadows(new BoxShadow { Color=Color.FromArgb((byte)(theme.Glow?62:34),theme.Primary.R,theme.Primary.G,theme.Primary.B),Blur=12,Spread=1 }) : default;
        }
        editor.GotFocus+=(_,_)=>Paint();
        editor.LostFocus+=(_,_)=>Paint();
        FollowChrome(frame,Paint);
    }

    private void AddWash(Grid bar,int col=0)
    {
        var wash=Place(bar,new SceneWash(),col);
        FollowChrome(wash,()=>wash.Show(visibleTheme,Dark));
    }

    // The ribbon uses just the free part of a header. It never overlays the
    // title or the action targets and has no effect on keyboard traversal.
    private void AddRibbon(Grid bar, int column,Control? label=null,double reserve=0)
    {
        var scene=Place(bar,new ThemeRibbon { Height=43,HorizontalAlignment=HorizontalAlignment.Right },column);
        var initial=label?.Margin ?? default;
        void Size()
        {
            double available=bar.ColumnDefinitions[column].ActualWidth;
            double width=Math.Clamp(available-Math.Max(reserve,available*0.26),0,490);
            if (visibleTheme==DesktopTheme.Floe || width<78) width=0;
            scene.Width=width;
            scene.IsVisible=width>0;
            if (label!=null) label.Margin=width>0 ? new Thickness(initial.Left,initial.Top,initial.Right+width+5,initial.Bottom):initial;
        }
        FollowChrome(scene,()=>{scene.Set(visibleTheme); Size();});
        bar.LayoutUpdated+=(_,_)=>Size();
        scene.AttachedToVisualTree+=(_,_)=>sceneFrame+=scene.Animate;
        scene.DetachedFromVisualTree+=(_,_)=>sceneFrame-=scene.Animate;
    }

    private sealed class SceneWash : Control
    {
        private IBrush? gradient;
        private IImage? texture;
        internal SceneWash() { IsHitTestVisible=false; ClipToBounds=true; }
        internal void Show(DesktopTheme theme,bool dark)
        {
            gradient=null;
            texture=theme.Texture;
            if (theme!=DesktopTheme.Floe && theme.Wash>0)
            {
                byte alpha=(byte)Math.Round(theme.Wash*2.55);
                gradient=new LinearGradientBrush
                {
                    StartPoint=new RelativePoint(0,0,RelativeUnit.Relative),
                    EndPoint=new RelativePoint(1,0.2,RelativeUnit.Relative),
                    GradientStops={
                        new GradientStop(Color.FromArgb(alpha,theme.Primary.R,theme.Primary.G,theme.Primary.B),0),
                        new GradientStop(Color.FromArgb((byte)(alpha/2),theme.Secondary.R,theme.Secondary.G,theme.Secondary.B),0.40),
                        new GradientStop(Color.FromArgb((byte)(alpha/2),theme.Primary.R,theme.Primary.G,theme.Primary.B),0.68),
                        new GradientStop(Color.FromArgb(alpha,theme.Secondary.R,theme.Secondary.G,theme.Secondary.B),1) }
                };
            }
            InvalidateVisual();
        }
        public override void Render(DrawingContext context)
        {
            if (gradient!=null) context.FillRectangle(gradient,new Rect(Bounds.Size));
            if (texture==null) return;
            using var opacity=context.PushOpacity(0.045);
            for(double x=0;x<Bounds.Width;x+=128) context.DrawImage(texture,new Rect(x,0,128,128));
        }
    }
}
