// SPDX-License-Identifier: MPL-2.0
// Thematic classification, preview and export. Pure computation is shared by
// the map, native preview and SVG/GeoJSON outputs; exports never mutate the map.
import { clone, t, finite, artifact, from64 } from '../../FloeHeavyEditorSupport/Web/runtime.js';
import { getLayer, editable, propertyName, transformGeometry, transformPosition, field, layerField } from './model.js';
import { palette, rampColors, graduatedBreaks, graduatedIndex } from './symbology.js';
import { makeMapSVG, paperSize } from './view.js';
import { exportGIS } from './formats.js';

const numeric=value=>value!==null&&value!==undefined&&value!==''&&Number.isFinite(Number(value));
const isHex=value=>typeof value==='string'&&/^#[0-9a-f]{6}$/i.test(value);
const shortNumber=value=>Number(Number(value).toPrecision(5));

export function thematicRamp(mode){
  return mode==='categorical'
    ? ['#2379b5','#de7d2e','#3b9b70','#b25aa1','#b3a52e','#4b4eb3','#bf5353','#55a5a3']
    : ['#eff6ff','#bfdbfe','#60a5fa','#2563eb','#1e3a8a'];
}

export function computeThematic(layer,options={}){
  if(layer.kind!=='vector')throw new Error(t('专题输出需要矢量图层。','Thematic output requires a vector layer.'));
  const name=propertyName(options.field),mode=options.mode==='categorical'?'categorical':'graduated';
  const method=options.method==='quantile'?'quantile':'equal';
  const features=layer.data.features;
  if(!features.length)throw new Error(t('图层里没有要素。','This layer has no features.'));
  const custom=Array.isArray(options.colors)?options.colors:[];
  if(custom.length&&(!custom.every(isHex)||custom.length<2||custom.length>16))throw new Error(t('专题色带需包含 2 至 16 个 #RRGGBB 颜色。','A thematic ramp needs 2 to 16 #RRGGBB colors.'));
  if(mode==='categorical'){
    const counts=new Map();
    for(const f of features){const key=String(f.properties[name]??'');counts.set(key,(counts.get(key)??0)+1);}
    const keys=[...counts.keys()].sort((a,b)=>(counts.get(b)-counts.get(a))||a.localeCompare(b,undefined,{numeric:true}));
    if(keys.length>64)throw new Error(t('分类超过 64 项，请改用数值分级或先筛选。','More than 64 categories; use graduated classes or filter first.'));
    const colors=custom.length?keys.map((_,i)=>custom[i%custom.length]):keys.map((_,i)=>palette[i%palette.length]);
    const classes=keys.map((value,index)=>({index,value,label:value||'∅',color:colors[index],count:counts.get(value)}));
    return {field:name,mode,method,total:features.length,classified:features.length,missing:0,classes,min:null,max:null,mean:null};
  }
  const values=features.map(f=>f.properties[name]).filter(numeric).map(Number);
  if(!values.length)throw new Error(t('该字段没有可用于分级的数值。','This field has no numeric values to classify.'));
  const breaks=graduatedBreaks(values,options.classes,method),count=breaks.length-1;
  const colors=custom.length?rampColors(custom,count):rampColors(null,count);
  const tallies=Array(count).fill(0);
  for(const value of values)tallies[graduatedIndex(value,breaks)]++;
  const classes=Array.from({length:count},(_,i)=>({
    index:i,min:breaks[i],max:breaks[i+1],
    label:`${shortNumber(breaks[i])} – ${shortNumber(breaks[i+1])}`,
    color:colors[i],count:tallies[i]
  }));
  const min=Math.min(...values),max=Math.max(...values);
  return {field:name,mode,method,total:features.length,classified:values.length,missing:features.length-values.length,
    classes,min,max,mean:values.reduce((a,b)=>a+b,0)/values.length};
}

export function thematicStyle(spec){
  return {mode:spec.mode,field:spec.field,method:spec.method,classes:Math.max(2,spec.classes.length),colors:spec.classes.map(c=>c.color)};
}

function thematicFeatureClass(feature,spec){
  const raw=feature.properties[spec.field];
  if(spec.mode==='categorical'){
    const value=String(raw??'');
    return spec.classes.find(c=>c.value===value)??null;
  }
  if(!numeric(raw))return null;
  const breaks=spec.classes.map(c=>c.min).concat([spec.classes.at(-1).max]);
  const index=graduatedIndex(raw,breaks);
  return index>=0?spec.classes[index]:null;
}

export function layerBoundsView(layer,projection){
  const located=layer.data.features.filter(f=>f.geometry);
  if(!located.length)throw new Error(t('图层没有可定位的几何要素。','This layer has no located geometry.'));
  let minX=Infinity,minY=Infinity,maxX=-Infinity,maxY=-Infinity;
  const include=position=>{
    const p=transformPosition(position,'EPSG:4326',projection);
    if(!p.every(Number.isFinite))throw new Error(t('图层坐标超出有效范围。','The layer has invalid coordinates.'));
    minX=Math.min(minX,p[0]);minY=Math.min(minY,p[1]);maxX=Math.max(maxX,p[0]);maxY=Math.max(maxY,p[1]);
  };
  const visit=coordinates=>{
    if(!Array.isArray(coordinates))return;
    if(typeof coordinates[0]==='number'){include(coordinates);return;}
    for(const child of coordinates)visit(child);
  };
  for(const f of located){
    const geographic=transformGeometry(f.geometry,layer.crs,'EPSG:4326');
    if(geographic.type==='GeometryCollection')for(const g of geographic.geometries)visit(g.coordinates);
    else visit(geographic.coordinates);
  }
  if(!Number.isFinite(minX)||!Number.isFinite(minY))throw new Error(t('无法计算图层范围。','Unable to calculate the layer extent.'));
  const padX=Math.max((maxX-minX)*.08,projection==='EPSG:4326'?1e-5:10),padY=Math.max((maxY-minY)*.08,projection==='EPSG:4326'?1e-5:10);
  const x0=minX-padX,x1=maxX+padX,y0=minY-padY,y1=maxY+padY;
  // layoutExtent interprets view.center in EPSG:4326 even when extent is projected.
  const geographicCenter=transformPosition([(x0+x1)/2,(y0+y1)/2],projection,'EPSG:4326');
  return {center:geographicCenter,zoom:2,extent:[x0,y0,x1,y1],extentCRS:projection};
}

export function registerThematic(e){
  const fields=[
    layerField(),
    field('field',t('专题字段','Thematic field'),'text'),
    field('mode',t('专题类型','Thematic type'),'select',{options:['graduated','categorical'],default:'graduated'}),
    field('method',t('分级方法','Classification method'),'select',{options:['equal','quantile'],default:'equal'}),
    field('classes',t('级数','Classes'),'number',{default:5,min:2,max:16}),
    field('colors',t('色带（#hex 列表，可留空）','Ramp (#hex list, optional)'),'json'),
    field('label',t('标签字段（可选）','Label field (optional)'),'text')
  ];
  e.register({id:'thematic.preview',title:t('专题分类预览','Thematic class preview'),group:t('专题输出','Thematic output'),access:'read',fields},a=>{
    const layer=getLayer(e,a.layer,'vector');
    return computeThematic(layer,a);
  });
  e.register({id:'thematic.apply',title:t('应用专题样式','Apply thematic style'),group:t('专题输出','Thematic output'),access:'edit',fields:[...fields,field('label',t('标签字段','Label field'),'text')]},a=>{
    const layer=editable(getLayer(e,a.layer,'vector'));
    const spec=computeThematic(layer,a);
    layer.style={...layer.style,...thematicStyle(spec),label:a.label?propertyName(a.label):(layer.style?.label??'')};
    return {layerID:layer.id,field:spec.field,mode:spec.mode,classCount:spec.classes.length};
  });
  e.register({id:'thematic.export',title:t('导出专题成果','Export thematic output'),group:t('专题输出','Thematic output'),access:'exportFile',fields:[
    ...fields,
    field('format',t('输出格式','Output format'),'select',{options:['both','svg','geojson'],default:'both'}),
    field('title',t('专题图标题','Map title'),'text'),
    field('paper',t('纸张','Paper'),'select',{options:['A4','A3','Letter'],default:'A4'}),
    field('orientation',t('方向','Orientation'),'select',{options:['landscape','portrait'],default:'landscape'}),
    field('extentMode',t('地图范围','Map extent'),'select',{options:['layer','view'],default:'layer'}),
    field('width',t('宽度（像素）','Width (pixels)'),'number',{default:1400,min:200,max:6000}),
    field('height',t('高度（像素）','Height (pixels)'),'number',{default:1000,min:200,max:6000})
  ]},async(a,signal)=>{
    if(signal?.aborted)throw new Error(t('已取消。','Cancelled.'));
    const layer=getLayer(e,a.layer,'vector'),spec=computeThematic(layer,a),format=['both','svg','geojson'].includes(a.format)?a.format:'both';
    const paper=['A4','A3','Letter'].includes(a.paper)?a.paper:'A4',orientation=a.orientation==='portrait'?'portrait':'landscape';
    const width=Math.max(200,Math.min(6000,Math.trunc(finite(a.width,1400)))),height=Math.max(200,Math.min(6000,Math.trunc(finite(a.height,1000))));
    if(width*height>16_777_216)throw new Error(t('输出尺寸过大。','The output size is too large.'));
    const stem=String(a.name??`${e.state.title}-${spec.field}`).replace(/[\\/:*?"<>|\u0000-\u001f]/g,'_').slice(0,120)||'thematic';
    const style=thematicStyle(spec),artifacts=[],files=[];
    let svg=null;
    if(format==='both'||format==='svg'){
      const themed=clone(layer);themed.style={...themed.style,...style,label:a.label?propertyName(a.label):(themed.style?.label??'')};
      const layout={...(e.state.layout??{}),title:String(a.title??`${e.state.title} · ${spec.field}`),paper,orientation,scaleDenominator:0,legend:true,north:true,scale:true};
      const size=paperSize(layout);
      const w=Math.round(size[0]*96/25.4),h=Math.round(size[1]*96/25.4);
      const projection=e.state.crs;
      const view=a.extentMode==='view'?null:layerBoundsView(layer,projection);
      svg=await makeMapSVG(e,{width:w,height:h,layers:[themed],view,layout});
      const item=artifact(stem+'.svg','image/svg+xml',svg);artifacts.push(item);files.push({name:item.name,mediaType:item.mediaType});
    }
    if(format==='both'||format==='geojson'){
      // Reuse the real GeoJSON exporter in EPSG:4326, then attach the exact class metadata.
      const exported=await exportGIS(e,{layer:layer.id,format:'geojson',name:stem},signal);
      const raw=JSON.parse(new TextDecoder().decode(from64(exported.artifacts[0].base64)));
      for(const feature of raw.features){
        const entry=thematicFeatureClass(feature,spec);
        feature.properties._theme_class=entry?.index??null;
        feature.properties._theme_label=entry?.label??null;
        feature.properties._theme_color=entry?.color??null;
      }
      const data=artifact(stem+'.geojson','application/geo+json',JSON.stringify(raw));
      const manifest={
        format:'org.floe.gis.thematic',version:1,title:String(a.title??`${e.state.title} · ${spec.field}`),
        projectTitle:e.state.title,layer:{id:layer.id,name:layer.name,crs:layer.crs},outputCRS:'EPSG:4326',
        field:spec.field,mode:spec.mode,method:spec.method,total:spec.total,classified:spec.classified,missing:spec.missing,
        min:spec.min,max:spec.max,mean:spec.mean,classes:spec.classes,files
      };
      const sidecar=artifact(stem+'-legend.json','application/json',JSON.stringify(manifest,null,2));
      artifacts.push(data,sidecar);
    }
    return {layerID:layer.id,field:spec.field,mode:spec.mode,classified:spec.classified,missing:spec.missing,classCount:spec.classes.length,artifacts};
  });
}
