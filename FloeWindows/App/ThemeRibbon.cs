// SPDX-License-Identifier: MPL-2.0
namespace Floe.Windows;

// All coordinates refer to the transparent 480 × 72 strip. Motion is local
// to this control. No particle, timer or pointer surface covers the document.
internal sealed class ThemeRibbon : Control
{
    private DesktopTheme theme=DesktopTheme.Floe;
    private ThemeLayer[] layers=[];
    private double time=1;
    private static readonly Geometry Star=Geometry.Parse("M0,-1 Q.08,-.12 1,0 Q.08,.12 0,1 Q-.08,.12 -1,0 Q-.08,-.12 0,-1Z");
    private static readonly Geometry Heart=Geometry.Parse("M0,.88 C-1.8,-.33 -.6,-1.25 0,-.5 C.6,-1.25 1.8,-.33 0,.88Z");
    private static readonly Geometry Leaf=Geometry.Parse("M-.8,.55 Q-.8,-.8 .85,-.6 Q.8,.8 -.8,.55Z");
    private static readonly Geometry Cloud=Geometry.Parse("M-1,.13 Q-.95,-.12 -.62,-.1 Q-.42,-.45 -.12,-.19 Q.23,-.6 .54,-.12 Q.86,-.13 1,.13Z");
    internal ThemeRibbon()
    {
        Height=36; VerticalAlignment=VerticalAlignment.Center;
        IsHitTestVisible=false; ClipToBounds=true;
    }

    internal void Set(DesktopTheme value)
    {
        theme=value;
        layers=value.Layers ?? Motifs(value);
        time=1;
        InvalidateVisual();
    }

    private static ThemeLayer[] Motifs(DesktopTheme value)
    {
        if (value.Holiday==null || value.Motion=="none") return [];
        var gold=Color.Parse("#FFE995");
        ThemeLayer L(string kind,int x,int y,int dx,int dy,int size,int delay,Color? color=null) =>
            new(kind,x,y,dx,dy,size,delay,color??gold);
        return value.Key switch
        {
            "spring_festival" or "lunar_eve" or "lantern" =>
                [L("glow",86,34,-2,-1,44,0),L("glow",37,41,2,-1,35,14),
                 L("spark",129,39,1,-6,15,16),L("spark",147,37,2,-5,11,27),
                 L("spark",368,44,-1,-2,13,40),L("spark",445,35,1,-2,12,52)],
            "christmas_eve" =>
                [L("glow",50,49,2,0,18,0),L("glow",76,48,-2,0,18,5),
                 L("glow",97,41,0,0,26,9),L("glow",120,42,0,0,24,17),L("glow",143,34,0,0,23,25),
                 L("glow",342,30,0,0,25,33),L("glow",363,38,0,0,25,40),L("glow",392,44,0,0,25,47),
                 L("glow",422,38,0,0,23,55),L("glow",456,23,0,0,25,63),L("spark",375,18,0,-2,12,67)],
            "mid_autumn" =>
                [L("glow",49,40,5,-5,55,0),L("cloud",24,43,69,-8,50,4,Colors.White),
                 L("spark",126,16,1,-3,12,14),L("spark",153,30,1,-3,10,30),
                 L("spark",329,40,2,-3,13,39),L("spark",419,22,1,-2,9,59)],
            "dragon_boat" => [L("wave",28,55,36,1,45,0,Colors.White),L("wave",80,60,61,-2,57,19,Colors.Aquamarine),
                 L("wave",434,57,-61,-2,61,30,Colors.White),L("spark",104,51,13,-19,13,32)],
            _ => Enumerable.Range(0,7).Select(i=>
            {
                string kind=value.Key switch
                {
                    "valentine" or "qixi" or "mothers_day"=>"heart",
                    "christmas" or "winter_solstice" or "laba"=>"snow",
                    "double_ninth" or "teachers_day" or "womens_day" or "easter"=>"leaf",
                    _=>"spark"
                };
                bool down=kind is "snow" or "leaf";
                return L(kind,i<4?16+i*41:338+(i-4)*47,down?7+i%3*9:48+i%2*9,
                    i%2==0?10:-8,down?34:-32,kind=="snow"?7:12+i%3*3,i*8,
                    kind=="snow"?Colors.AliceBlue:i%2==1?value.Primary:value.Secondary);
            }).ToArray()
        };
    }

    internal void Animate(double t) { time=t; if (IsEffectivelyVisible) InvalidateVisual(); }

    public override void Render(DrawingContext context)
    {
        if (theme==DesktopTheme.Floe || Bounds.Width<=0) return;
        double scale=Math.Min(Bounds.Width/480,Bounds.Height/72);
        double gap=(Bounds.Width-480*scale)/2;
        if (theme.Holiday!=null && gap>1)
        {
            Draw(context,scale,0,new Rect(0,0,166,72));
            Draw(context,scale,2*gap,new Rect(315,0,165,72));
        }
        else Draw(context,scale,gap,new Rect(0,0,480,72));
    }

    private void Draw(DrawingContext context,double scale,double left,Rect clip)
    {
        using var offset=context.PushTransform(Matrix.CreateTranslation(left,(Bounds.Height-72*scale)/2));
        using var zoom=context.PushTransform(Matrix.CreateScale(scale,scale));
        using var bounds=context.PushClip(clip);
        double lift=Math.Sin(time*Math.PI);
        if (theme.Ribbon!=null)
        {
            if (theme.Holiday!=null && time<1)
            {
                // A slight independent shift of the lanterns or the boat.
                using (context.PushClip(new Rect(0,0,240,72)))
                using (context.PushTransform(Matrix.CreateTranslation(theme.Motion=="sway"?Math.Sin(time*2*Math.PI)*3*lift:0,
                    theme.Motion=="drift"?-3*lift:0)))
                    context.DrawImage(theme.Ribbon,new Rect(0,0,480,72));
                using (context.PushClip(new Rect(240,0,240,72))) context.DrawImage(theme.Ribbon,new Rect(0,0,480,72));
            }
            else context.DrawImage(theme.Ribbon,new Rect(0,0,480,72));
        }
        if (time>=1) return;
        foreach (var part in layers)
        {
            double t=(time*100-part.Delay)/(theme.Key=="christmas_eve"?Math.Min(31,100-part.Delay):100-part.Delay);
            if (t<=0 || t>=1) continue;
            var s=t*t*(3-2*t);
            double x=part.X+part.Dx*s,y=part.Y+part.Dy*s;
            var r=part.Size/2d;
            using var alpha=context.PushOpacity(Math.Sin(t*Math.PI)*(part.Kind=="cloud"?0.74:0.93));
            using var at=context.PushTransform(Matrix.CreateTranslation(x,y));
            var ink=new SolidColorBrush(part.Color);
            switch (part.Kind)
            {
                case "glow":
                    var light=new RadialGradientBrush { GradientStops={
                        new GradientStop(Colors.White,0),new GradientStop(part.Color,0.16),
                        new GradientStop(Color.FromArgb(0,part.Color.R,part.Color.G,part.Color.B),1)} };
                    context.DrawEllipse(light,null,default,r,r);
                    break;
                case "snow": context.DrawEllipse(ink,null,default,r,r); break;
                case "wave":
                    context.DrawLine(new Pen(ink,2),new Point(-r,0),new Point(r,0));
                    context.DrawLine(new Pen(ink,1),new Point(-r*.6,5),new Point(r*.4,5));
                    break;
                default:
                    using (context.PushTransform(Matrix.CreateScale(r,r)))
                    using (context.PushTransform(Matrix.CreateRotation(part.Kind=="leaf"?s*1.7:0)))
                        context.DrawGeometry(ink,null,part.Kind switch
                            { "cloud"=>Cloud, "leaf"=>Leaf, "heart"=>Heart, _=>Star });
                    break;
            }
        }
    }
}
