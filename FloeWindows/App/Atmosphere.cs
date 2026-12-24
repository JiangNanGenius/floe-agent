// SPDX-License-Identifier: MPL-2.0
using System.Diagnostics;

namespace Floe.Windows;

// A single non-interactive background. Geometry and materials are shared;
// frames only update drawing commands. No child layout or bitmap decoding.
internal sealed class Atmosphere : Control
{
    private readonly DispatcherTimer tick=new() { Interval=TimeSpan.FromMilliseconds(42) };
    private readonly Stopwatch clock=new();
    private readonly record struct Particle(double U,double V,double Phase,int Depth,int Hue,double Variation);
    private readonly Particle[] particles;
    private readonly Rect[] exclusions=new Rect[8];
    private int count;
    private Control?[] avoid=[];
    private ScrollViewer? viewport;
    private StackPanel? history;
    private DesktopTheme style=DesktopTheme.Floe;
    private readonly IBrush[] colors=new IBrush[5];
    private readonly Pen[] trails=new Pen[5];
    private static readonly Geometry Crystal=Geometry.Parse(
        "M0,-1 V1 M-.25,-.72 L0,-.5 .25,-.72 M-.25,.72 L0,.5 .25,.72 "+
        "M-.866,-.5 L.866,.5 M-.75,-.14 L-.43,-.25 -.5,-.57 M.75,.14 L.43,.25 .5,.57 "+
        "M-.866,.5 L.866,-.5 M-.75,.14 L-.43,.25 -.5,.57 M.75,-.14 L.43,-.25 .5,-.57");
    private static readonly Geometry Leaf=Geometry.Parse("M-1,0 Q0,-1.22 1,0 Q0,1.22 -1,0Z");
    private static readonly Geometry Heart=Geometry.Parse("M0,.94 C-1.9,-.31 -.55,-1.43 0,-.5 C.55,-1.43 1.9,-.31 0,.94Z");
    private static readonly Geometry Petal=Geometry.Parse("M-.84,-.05 Q-.53,-1.26 .83,-.55 L.63,-.2 .99,.07 Q.04,1.14 -.84,-.05Z");
    private static readonly Pen Ice=new(Brushes.White,0.16);
    private static readonly Pen Frost=new(Brush.Parse("#5385AE"),0.21);
    private static readonly Pen Rim=new(Brush.Parse("#578DB6"),0.65);
    private bool dark, active;
    private static readonly IBrush SnowWash=new LinearGradientBrush
    {
        StartPoint=new RelativePoint(0,0,RelativeUnit.Relative),
        EndPoint=new RelativePoint(1,0,RelativeUnit.Relative),
        GradientStops={
            new GradientStop(Color.Parse("#1576BBEC"),0),
            new GradientStop(Colors.Transparent,0.29),
            new GradientStop(Colors.Transparent,0.71),
            new GradientStop(Color.Parse("#1376BBEC"),1) }
    };
    internal string Kind {get; private set;}="none";
    internal bool Running => tick.IsEnabled;

    internal Atmosphere()
    {
        ClipToBounds=true;
        IsHitTestVisible=false;
        var random=new Random(258);
        particles=Enumerable.Range(0,102).Select(i=>new Particle(random.NextDouble(),random.NextDouble(),
            random.NextDouble()*Math.Tau,i%3,random.Next(5),0.76+random.NextDouble()*0.47)).ToArray();
        tick.Tick+=(_,_)=>{ if (CanRun) InvalidateVisual(); else Stop(); };
        AttachedToVisualTree+=(_,_)=>Resume();
        DetachedFromVisualTree+=(_,_)=>Pause();
        LayoutUpdated+=(_,_)=>{if (active && Running!=CanRun) Resume();};
    }

    internal void Avoid(ScrollViewer scroll,StackPanel messages,params Control?[] items)
    {
        viewport=scroll;
        history=messages;
        avoid=items;
    }
    private bool CanRun=>active && IsEffectivelyVisible && Bounds.Width>0 && Bounds.Height>0 && TopLevel.GetTopLevel(this)!=null;
    private void Stop() { tick.Stop(); clock.Stop(); }
    internal void Pause()
    {
        if (!active) return;
        active=false;
        Stop();
        InvalidateVisual();
    }
    private void Resume()
    {
        if (CanRun) {clock.Start(); tick.Start();}
        else Stop();
    }
    internal void Play(DesktopTheme theme,string choice,bool night)
    {
        string kind=ThemeCatalog.Effect(theme,choice);
        if (kind=="none") { Pause(); Kind=kind; return; }
        if (style!=theme || Kind!=kind || dark!=night)
        {
            style=theme; Kind=kind; dark=night;
            clock.Reset();
            colors[0]=new SolidColorBrush(theme.Primary);
            colors[1]=new SolidColorBrush(theme.Secondary);
            colors[2]=Brush.Parse("#F9BA48");
            colors[3]=Brush.Parse("#FF744C");
            colors[4]=Brush.Parse("#FFDF8A");
            for(int i=0;i<trails.Length;i++) trails[i]=new Pen(colors[i],1.2);
        }
        active=true;
        Resume();
        InvalidateVisual();
    }

    private void Protect(Control? view,Rect? clip=null)
    {
        if (view==null || !view.IsEffectivelyVisible || view.Bounds.Height<=0 ||
            view.TranslatePoint(default,this) is not { } anchor) return;
        var box=new Rect(anchor,view.Bounds.Size);
        if (clip!=null) box=box.Intersect(clip.Value);
        if (box.Width>0 && box.Height>0) exclusions[count++]=box.Inflate(3);
    }
    private bool Clear(double x,double y,double r)
    {
        var bounds=new Rect(x-r,y-r,2*r,2*r);
        for(int i=0;i<count;i++) if (exclusions[i].Intersects(bounds)) return false;
        return true;
    }

    public override void Render(DrawingContext context)
    {
        if (!CanRun) return;
        count=0;
        if (viewport is { IsEffectivelyVisible:true } && history is { Children.Count:>0 } &&
            viewport.TranslatePoint(default,this) is { } origin &&
            history.TranslatePoint(default,this) is { } start)
        {
            // A ScrollViewer stretches short transcripts to fill the viewport.
            // Only shield the occupied rows, using the actual last row edge.
            var last=history.Children[^1];
            double bottom=last.Bounds.Bottom+last.Margin.Bottom;
            var rows=new Rect(start,new Size(history.Bounds.Width,Math.Max(0,bottom)));
            var occupied=rows.Intersect(new Rect(origin,viewport.Bounds.Size));
            if (occupied.Height>0 && occupied.Width>0) exclusions[count++]=occupied.Inflate(6);
        }
        if (!dark && Kind=="snow" && avoid.Length>0 && avoid[^1]?.IsEffectivelyVisible==true)
            context.FillRectangle(SnowWash,new Rect(Bounds.Size));
        foreach(var region in avoid) Protect(region);
        double w=Bounds.Width,h=Bounds.Height,t=clock.Elapsed.TotalSeconds*style.Speed/100;
        int n=Math.Clamp((int)(w*h/15400*(0.58+style.Density*.37)),12,34*style.Density);
        if (Kind=="fireworks") { Fireworks(context,t,w,h); n/=2; }
        if (Kind=="meteors") n=Math.Min(n,6);
        for(int i=0;i<n;i++)
        {
            var p=particles[i];
            double wind=style.Wind*.15;
            double period=(14+p.Depth*17)*p.Variation;
            double y=(p.V*(h+40)+t*period)%(h+40)-20;
            // Do not correlate a particle's size or type with the side of
            // the window. The sequence stays evenly spread at small counts.
            double u0=(.10+.61803398875*i+.06*p.U)%1;
            double x=w*(u0+.045*Math.Sin(Math.Tau*u0+Math.PI));
            x+=(wind*t+Math.Sin(t*(.55+p.Depth*.23)+p.Phase)*(7+p.Depth*3));
            x=((x+15)%(w+30)+w+30)%(w+30)-15;
            if (Kind is "hearts" or "fireflies" or "fireworks") y=h-y;
            if (Kind=="fireflies") y+=Math.Cos(t+p.Phase)*14;
            double central=1-Math.Min(1,Math.Abs(x/w-.5)*2);
            double weight=1-.39*central*Math.Min(1,y/(h*.25));
            for (int j=0;j<count;j++)
            {
                var blocked=exclusions[j];
                double dx=Math.Max(0,Math.Max(blocked.Left-x,x-blocked.Right));
                double dy=Math.Max(0,Math.Max(blocked.Top-y,y-blocked.Bottom));
                weight*=Math.Clamp((Math.Sqrt(dx*dx+dy*dy)-8)/24,0,1);
            }
            double strength=Math.Clamp((.39+.16*p.Depth)*weight,0,1);
            double r=(1.2+p.Depth*.93)*p.Variation;
            var ink=colors[p.Hue];
            if (Kind=="meteors")
            {
                double u=(p.V+t/(5+i*.37))%1;
                if (u>.31) continue;
                u/=.31;
                x=w*(.24+p.U*.92)-u*216;
                y=h*(.06+p.V*.45)+u*107;
                if(!Clear(x+33,y-15,38)) continue;
                for(int j=0;j<7;j++)
                {
                    using var fade=context.PushOpacity(Math.Sin(u*Math.PI)*(7-j)/10);
                    context.DrawLine(trails[j==0?2:1],new Point(x+j*9,y-j*4.5),new Point(x+j*9+9,y-j*4.5-4.5));
                    if (j==0) context.DrawEllipse(Brushes.FloralWhite,null,new Point(x,y),2,2);
                }
                continue;
            }
            if (!Clear(x,y,10)) continue;
            using var opacity=context.PushOpacity(strength);
            using var at=context.PushTransform(Matrix.CreateTranslation(x,y));
            if (Kind=="snow")
            {
                if (p.Depth==2 && i%2==0)
                {
                    using var spin=context.PushTransform(Matrix.CreateRotation(.27*t+p.Phase));
                    using var size=context.PushTransform(Matrix.CreateScale(2.5*r,2.5*r));
                    context.DrawGeometry(null,dark?Ice:Frost,Crystal);
                }
                else
                {
                    using (context.PushOpacity(.18)) context.DrawEllipse(Brushes.LightSkyBlue,null,default,r*1.9,r*1.9);
                    IBrush flake=dark ? p.Hue==1?Brushes.Cornsilk:Brushes.AliceBlue :
                        p.Hue==1?Brushes.Ivory:Brushes.LightBlue;
                    context.DrawEllipse(flake,dark?null:Rim,default,r,r);
                }
            }
            else if (Kind is "fireflies" or "fireworks")
            {
                using var breathing=context.PushOpacity(.53+.43*Math.Sin(t*1.6+p.Phase));
                using (context.PushOpacity(.22)) context.DrawEllipse(colors[2],null,default,r*2.7,r*2.7);
                context.DrawEllipse(colors[2],null,default,r*.87,r*.87);
            }
            else
            {
                using var spin=context.PushTransform(Matrix.CreateRotation(Kind=="hearts"?.19*Math.Sin(t+p.Phase):p.Phase+t*.7));
                using var size=context.PushTransform(Matrix.CreateScale(r*1.9,r*1.9));
                if (Kind=="confetti") context.FillRectangle(ink,new Rect(-.45,-.72,.9,1.44));
                else context.DrawGeometry(Kind=="hearts"?Brushes.IndianRed:Kind=="petals"?Brushes.HotPink:ink,null,
                    Kind=="hearts"?Heart:Kind=="petals"?Petal:Leaf);
            }
        }
    }

    private void Fireworks(DrawingContext context,double t,double w,double h)
    {
        for(int slot=0;slot<(style.Density==1?2:3);slot++)
        {
            double cycle=(t+slot*2.42+.64)/8.4;
            double u=cycle%1*4.1;
            if (u>=1) continue;
            var seed=particles[((int)cycle*3+slot)%particles.Length];
            double x=w*(slot==1?.76+.10*seed.U:.13+.12*seed.U);
            double y=h*(.47+seed.V*.19);
            var radius=Math.Min(Math.Min(w,h)*.16,96)*seed.Variation;
            int points=10+style.Density*3;
            for (int i=0;i<points;i++)
            {
                double a=i*Math.Tau/points+seed.Phase;
                double r=radius*(i%2==0?1:.72);
                Point Path(double v)=>new(x+r*Math.Cos(a)*(1-Math.Exp(-v*4))+style.Wind*.12*v,
                    y+r*Math.Sin(a)*(1-Math.Exp(-v*4))+r*.66*v*v);
                for(int j=0;j<4;j++)
                {
                    double v=u-j*.024;
                    if (v<=0) break;
                    var p=Path(v);
                    var q=Path(Math.Max(0,v-.024));
                    if (!Clear(p.X,p.Y,12) || !Clear(q.X,q.Y,12)) continue;
                    using var fade=context.PushOpacity(Math.Sin(Math.PI*Math.Sqrt(u))*(4-j)*.225);
                    context.DrawLine(trails[i%3+2],p,q);
                    if(j==0) context.DrawEllipse(colors[i%3+2],null,p,2.1,2.1);
                }
            }
        }
    }
}
