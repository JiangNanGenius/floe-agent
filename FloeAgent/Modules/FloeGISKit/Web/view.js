// SPDX-License-Identifier: MPL-2.0
import Map from 'ol/Map.js';
import View from 'ol/View.js';
import Collection from 'ol/Collection.js';
import VectorLayer from 'ol/layer/Vector.js';
import ImageLayer from 'ol/layer/Image.js';
import TileLayer from 'ol/layer/Tile.js';
import VectorSource from 'ol/source/Vector.js';
import ImageStatic from 'ol/source/ImageStatic.js';
import XYZ from 'ol/source/XYZ.js';
import GeoJSON from 'ol/format/GeoJSON.js';
import Draw from 'ol/interaction/Draw.js';
import Modify from 'ol/interaction/Modify.js';
import Translate from 'ol/interaction/Translate.js';
import Snap from 'ol/interaction/Snap.js';
import { Style, Fill, Stroke, Circle as CircleStyle, Text as TextStyle } from 'ol/style.js';
import { register } from 'ol/proj/proj4.js';
import * as THREE from 'three';
import { OrbitControls } from 'three/addons/controls/OrbitControls.js';
import { element, t, finite, clone, from64, bytes64, escapeXML } from '../../FloeHeavyEditorSupport/Web/runtime.js';
import { proj4, turf, getLayer, editable, gridSample, transformGeometry, transformPosition, projectedBounds, unwrapGeometry, field, layerField, layerOptions, WEB_HALF, defineCRS, layerEvidence } from './model.js';
import { rasterStatistics, resampleRaster } from './analysis.js';
import { sql, encodePNG, geometryBounds, readImage } from './formats.js';
import { gisUI } from './native.js';
import { gis2DViewOptions, gisInputPolicy, gisNavigationInteractions, gisDrawConditions, gisModifyConditions, gisTranslateConditions, guardGISEditInteraction, gisVertexClick, gisGraticule, gisEditNotice } from './input.js';
import { vectorColor, vectorFill, legendEntries, rasterRGBA, palette } from './symbology.js';
const format=new GeoJSON();
const editorValue=(layer,key,value)=>layer.fields?.find(f=>f.name===key)?.type==='json'||typeof value==='object'?JSON.stringify(value):String(value??'');
function olStyle(layer,selected) {
  return feature=>{const color=vectorColor(layer,feature.getProperties()),highlight=selected.has(String(feature.getId()));return new Style({fill:new Fill({color:highlight?'#ffb22b66':vectorFill(layer,color)}),stroke:new Stroke({color:highlight?'#e28a00':color,width:(layer.style?.width??2)+(highlight?2:0)}),image:new CircleStyle({radius:(layer.style?.radius??5)+(highlight?2:0),fill:new Fill({color}),stroke:new Stroke({color:highlight?'#ffb22b':'#ffffff',width:2})}),text:layer.style?.label?new TextStyle({text:String(feature.get(layer.style.label)??''),font:'13px -apple-system,sans-serif',offsetY:-12,fill:new Fill({color:'#20252e'}),stroke:new Stroke({color:'white',width:3})}):undefined});};
}
export function rasterCanvas(layer){const canvas=document.createElement('canvas');canvas.width=layer.width;canvas.height=layer.height;const context=canvas.getContext('2d'),image=context.createImageData(layer.width,layer.height);image.data.set(rasterRGBA(layer));context.putImageData(image,0,0);return canvas;}
export function paperSize(layout={}){const mm={A4:[297,210],A3:[420,297],Letter:[279.4,215.9]}[layout.paper]??[297,210];return layout.orientation==='portrait'?[Math.min(...mm),Math.max(...mm)]:[Math.max(...mm),Math.min(...mm)];}
export class GISView {
  constructor(engine){this.e=engine;for(const key of ['mode','tool','page','multiselect','snapping','fingerDrawing','terrainFactor','filter','sort','sortDescending','onlySelected','vertexAction','drawing'])Object.defineProperty(this,key,{get:()=>gisUI(engine)[key],set:value=>{gisUI(engine)[key]=value;engine.notifyPresentation?.();}});this.sources=new globalThis.Map();this.olLayers=new globalThis.Map();this.resources=[];this.generation=0;}
  chooseSelection(selection){if(this.e.nativeChrome){this.e.perform('gis.ui.selection',selection).catch(()=>{});}else{this.e.selection=selection;this.refreshSelection();}}
  nativeCanvasAction(action){if(action==='finishDrawing'||action==='abortDrawing'){if(!this.draw)throw new Error(t('请先选择绘图工具。','Choose a drawing tool first.'));if(action==='finishDrawing')this.draw.finishDrawing();else this.draw.abortDrawing();return;}if(!this.map)throw new Error(t('请先打开地图视图。','Open the map view first.'));const view=this.map.getView();if(action==='zoomIn'||action==='zoomOut')view.setZoom((view.getZoom()??2)+(action==='zoomIn'?1:-1));else if(action==='fitLayer'){const current=this.e.state.layers.find(l=>l.id===this.e.selection?.layer),source=this.sources.get(current?.id),extent=source?.getExtent();if(extent?.every(Number.isFinite))view.fit(extent,{padding:[30,30,30,30],maxZoom:18});else if(current?.bounds)view.fit(projectedBounds(current.bounds,current.kind==='tiles'?'EPSG:4326':current.crs,view.getProjection().getCode()),{padding:[20,20,20,20]});}this.captureView();}

  // A rejected edit command must never stay invisible: name the failure, clear
  // the transient drawing flag and rebuild the map from the unchanged document
  // so the canvas and the saved work agree again. The message stays in the
  // native status bar until the next successful edit or tool change.
  async editFailure(error){const e=this.e,message=error?.message??String(error);this.drawing=false;if(e.nativeChrome)e.perform('gis.ui.drawing',{active:false}).catch(()=>{});await this.render().catch(()=>{});gisUI(e).editError=message;e.status(message,true);e.notifyPresentation?.();}
  editCommitted(){const e=this.e;if(gisUI(e).editError){gisUI(e).editError=null;e.notifyPresentation?.();}}

  captureView(){if(!this.map?.getSize()?.every(v=>v>0))return;const view=this.map.getView(),projection=view.getProjection().getCode();this.e.liveView={center:transformPosition(view.getCenter(),projection,'EPSG:4326'),zoom:view.getZoom(),extent:view.calculateExtent(this.map.getSize()),extentCRS:projection};this.lastLiveView=this.e.liveView;this.e.notifyPresentation?.();}
  disposeMap(){if(this.mapState===this.e.state&&this.e.liveView===this.lastLiveView)this.captureView();this.map?.setTarget(undefined);this.map?.dispose();this.map=null;for(const dispose of this.resources)dispose();this.resources=[];this.sources.clear();this.olLayers.clear();this.draw=null;this.modify=null;}
  dispose(){this.generation++;this.disposeMap();this.disposeTerrain?.();this.disposeTerrain=null;}
  async render() {
    const generation=++this.generation,e=this.e;register(proj4);this.disposeMap();this.disposeTerrain?.();this.disposeTerrain=null;
    e.sidebar.replaceChildren();e.inspector.replaceChildren();e.canvas.replaceChildren();if(!e.nativeChrome){this.sidebar();this.inspector();}
    e.canvas.onkeydown=event=>{if(event.target.closest('input,textarea,select,dialog'))return;const modifier=event.metaKey||event.ctrlKey;let command;if(modifier&&event.key.toLowerCase()==='c')command='feature.copy';if(modifier&&event.key.toLowerCase()==='x')command='feature.cut';if(modifier&&event.key.toLowerCase()==='v')command='feature.paste';if((event.key==='Delete'||event.key==='Backspace')&&e.selection?.features?.length)command='feature.delete';if(command){event.preventDefault();e.perform(command,{layer:e.selection?.layer}).catch(()=>{});}if(event.key==='Escape'){this.draw?.abortDrawing();e.selection={layer:e.selection?.layer,features:[]};this.refreshSelection();}};
    const tabs=e.nativeChrome?document.createDocumentFragment():element('div',{class:'canvas-tools'});for(const [mode,label]of [['map',t('地图','Map')],['table',t('属性表','Table')],['terrain',t('三维地形','3D terrain')],['layout',t('制图','Layout')]])tabs.append(element('button',{text:label,class:this.mode===mode?'active':'',onclick:()=>{this.mode=mode;this.render().catch(error=>e.status(error.message,true));}}));
    if(!e.nativeChrome){tabs.append(element('button',{text:t('属性','Inspector'),onclick:()=>this.openInspector()}));e.canvas.append(tabs);}this.surface=element('div',{class:'canvas-frame'});this.surface.style.height=e.nativeChrome?'100%':'calc(100% - 56px)';e.canvas.append(this.surface);
    if(this.mode==='table'){if(!e.nativeChrome)this.table();}else if(this.mode==='terrain')this.terrain();else if(this.mode==='layout')await this.layout(generation);else await this.mapView(tabs,generation,this.surface);
  }
  openInspector(){const dialog=element('dialog'),body=element('div');this.inspector(body);dialog.append(body,element('button',{text:t('完成','Done'),onclick:()=>dialog.close()}));document.body.append(dialog);dialog.addEventListener('close',()=>dialog.remove());dialog.showModal();}
  sidebar(){
    const e=this.e;e.sidebar.append(element('h3',{text:t('图层','Layers')}),element('button',{text:'+ '+t('矢量图层','Vector layer'),onclick:()=>e.showAction(e.command('layer.create'))}));
    const groups=new Set(['',...e.state.layers.map(l=>l.group||'')]);for(const group of groups){const layers=e.state.layers.filter(l=>(l.group||'')===group);if(!layers.length)continue;if(group)e.sidebar.append(element('button',{text:group,onclick:()=>e.showAction(e.command('group.properties'),{group,name:group,visible:layers.some(l=>l.visible),locked:layers.every(l=>l.locked)})}));
      for(const layer of [...layers].reverse()){const row=element('div',{class:'outline-item'+(e.selection?.layer===layer.id?' selected':'')});row.append(element('input',{type:'checkbox',checked:layer.visible,'aria-label':t('显示','Show')+' '+layer.name,onchange:event=>e.perform('layer.properties',{layer:layer.id,visible:event.target.checked}).catch(()=>{})}),element('button',{text:(layer.kind==='raster'?'▧ ':layer.kind==='tiles'?'▦ ':'◇ ')+layer.name,onclick:()=>{if(e.selection?.layer!==layer.id)this.page=0;e.selection={layer:layer.id,features:[]};this.render().catch(error=>e.status(error.message,true));}}),element('span',{class:'muted',text:layer.locked?'🔒':''}));e.sidebar.append(row);}
    }
    if(e.state.bookmarks.length){e.sidebar.append(element('h3',{text:t('书签','Bookmarks')}));for(const bookmark of e.state.bookmarks)e.sidebar.append(element('button',{text:bookmark.name,onclick:()=>{e.liveView={...clone(bookmark),fit:true};this.render().catch(error=>e.status(error.message,true));}}));}
    e.sidebar.append(element('h3',{text:t('坐标系','Coordinate system')}),element('p',{class:'muted',text:e.state.crs}),element('button',{text:t('导入数据','Import data'),onclick:()=>globalThis.webkit?.messageHandlers?.floeEditor?.postMessage({type:'import'})}));
  }
  inspector(target=this.e.inspector){
    const e=this.e;target.replaceChildren();const layer=e.state.layers.find(l=>l.id===e.selection?.layer);if(!layer){target.append(element('p',{class:'muted',text:t('选择图层，或导入数据开始编辑。','Choose a layer or import data to begin.')}));return;}
    target.append(element('h3',{text:layer.name}),element('p',{class:'muted',text:layer.crs}),element('button',{text:t('图层属性','Layer properties'),onclick:()=>e.showAction(e.command('layer.properties'),{...layer,layer:layer.id})}));
    if(layer.kind==='vector'){
      const selected=layer.data.features.filter(f=>(e.selection?.features??[]).map(String).includes(String(f.id)));target.append(element('p',{text:`${t('要素','Features')}: ${layer.data.features.length} · ${t('已选','Selected')}: ${selected.length}`}),element('button',{text:t('样式与标签','Style & labels'),onclick:()=>e.showAction(e.command('layer.style'),{...layer.style,layer:layer.id})}));
      for(const feature of selected.slice(0,12)){target.append(element('h3',{text:String(feature.properties.name??feature.id)}));for(const [key,value]of Object.entries(feature.properties))target.append(element('label',{class:'property'},element('span',{text:key}),element('input',{value:editorValue(layer,key,value),disabled:layer.locked,onchange:event=>e.perform('attribute.set',{layer:layer.id,feature:feature.id,field:key,value:event.target.value}).catch(()=>{})})));}
      if(selected.length){target.append(element('div',{class:'row'},...['copy','cut','paste','duplicate','delete'].map(action=>element('button',{text:{copy:t('复制','Copy'),cut:t('剪切','Cut'),paste:t('粘贴','Paste'),duplicate:t('副本','Duplicate'),delete:t('删除','Delete')}[action],disabled:action!=='copy'&&layer.locked,onclick:()=>e.perform('feature.'+action,{layer:layer.id}).catch(()=>{})}))),element('button',{text:t('编辑节点','Edit vertices'),onclick:()=>e.showAction(e.command('feature.node'),{layer:layer.id,feature:selected[0].id})}),element('button',{text:t('测量','Measure'),onclick:async()=>{try{const response=await e.perform('query.measure',{layer:layer.id});e.showResult(t('测量结果','Measurements'),response.result);}catch{}}}));}
      else if(e.gisClipboard)target.append(element('button',{text:t('粘贴要素','Paste features'),disabled:layer.locked,onclick:()=>e.perform('feature.paste',{layer:layer.id}).catch(()=>{})}));
      target.append(element('h3',{text:t('图例','Legend')}));for(const item of legendEntries(layer))target.append(element('div',{class:'row'},element('span',{style:`display:inline-block;width:16px;height:12px;background:${item.color}`}),element('span',{text:item.label})));
    }else if(layer.kind==='raster'){
      target.append(element('p',{text:`${layer.width} × ${layer.height} · ${layer.bands.length} `+t('波段','bands')}));const select=element('select',{'aria-label':t('色带','Palette')},['terrain','gray','classes','rgb'].map(value=>element('option',{value,text:{terrain:t('地形','Terrain'),gray:t('灰度','Grayscale'),classes:t('分类','Classes'),rgb:'RGB'}[value]})));select.value=layer.style?.palette??'terrain';select.disabled=layer.locked;select.onchange=()=>e.perform('raster.style',{layer:layer.id,palette:select.value,band:layer.style?.band??0}).catch(()=>{});target.append(select,element('button',{text:t('栅格统计','Raster statistics'),onclick:async()=>{try{const response=await e.perform('raster.statistics',{layer:layer.id});e.showResult(t('栅格统计','Raster statistics'),response.result);}catch{}}}));
    }else target.append(element('p',{text:t('瓦片数：','Tiles: ')+layer.tileCount}));
    target.append(element('h3',{text:t('导出','Export')}),element('button',{text:t('数据／工程','Data / project'),onclick:()=>e.showAction(e.command('file.export'),{layer:layer.id})}));
  }
  refreshSelection(){const e=this.e;for(const layer of e.state.layers.filter(l=>l.kind==='vector'))this.olLayers.get(layer.id)?.setStyle(olStyle(layer,new Set((e.selection?.layer===layer.id?e.selection.features:[]).map(String))));if(!e.nativeChrome)this.inspector();}
  async mapView(tools,generation,surface){
    const e=this.e,layers=[],sources=new globalThis.Map(),olLayers=new globalThis.Map(),resources=[],projection=defineCRS(e.state.crs);let stale=false;
    const disposeLocal=()=>{for(const dispose of resources)dispose();};
    try{for(const layer of e.state.layers){
      if(layer.kind==='vector'){
        const collection={...layer.data,features:layer.data.features.map(f=>({...f,geometry:transformGeometry(unwrapGeometry(transformGeometry(f.geometry,layer.crs,'EPSG:4326'),(e.liveView??e.state.view).center?.[0]),'EPSG:4326',projection)}))},features=format.readFeatures(collection);for(let i=0;i<features.length;i++){features[i].setId(layer.data.features[i].id);features[i].set('_floeLayer',layer.id);}
        const source=new VectorSource({features,wrapX:false}),olLayer=new VectorLayer({source,visible:layer.visible,opacity:layer.opacity,style:olStyle(layer,new Set((e.selection?.layer===layer.id?e.selection.features:[]).map(String)))});sources.set(layer.id,source);olLayers.set(layer.id,olLayer);layers.push(olLayer);
      }else if(layer.kind==='raster')layers.push(new ImageLayer({visible:layer.visible,opacity:layer.opacity,source:new ImageStatic({url:rasterCanvas(layer).toDataURL('image/png'),projection:layer.crs,imageExtent:layer.bounds})}));
      else if(layer.kind==='tiles'){
        const SQL=await sql();if(generation!==this.generation){stale=true;break;}const db=new SQL.Database(from64(layer.base64)),statement=db.prepare('SELECT tile_data FROM tiles WHERE zoom_level=? AND tile_column=? AND tile_row=?'),urls=new Set();let active=true;
        resources.push(()=>{active=false;for(const url of urls)URL.revokeObjectURL(url);urls.clear();statement.free();db.close();});
        const source=new XYZ({projection:'EPSG:3857',wrapX:false,minZoom:Number(layer.metadata.minzoom??0),maxZoom:Number(layer.metadata.maxzoom??22),url:'offline://{z}/{x}/{y}',tileLoadFunction:(tile,src)=>{if(!active){tile.setState(4);return;}const [z,x,y]=src.replace('offline://','').split('/').map(Number);if(![z,x,y].every(Number.isInteger)){tile.setState(4);return;}statement.bind([z,x,2**z-y-1]);const data=statement.step()?statement.get()[0]:null;statement.reset();if(!data){tile.setState(4);return;}const mime=/jpe?g/i.test(layer.metadata.format)?'image/jpeg':/webp/i.test(layer.metadata.format)?'image/webp':'image/png',url=URL.createObjectURL(new Blob([data],{type:mime}));urls.add(url);const image=tile.getImage();image.onload=image.onerror=()=>{URL.revokeObjectURL(url);urls.delete(url);};image.src=url;}});resources.push(()=>source.dispose());layers.push(new TileLayer({source,visible:layer.visible,opacity:layer.opacity}));
      }
    }}catch(error){disposeLocal();throw error;}
    if(stale||generation!==this.generation){disposeLocal();return;}this.resources=resources;this.sources=sources;this.olLayers=olLayers;
    const current=e.state.layers.find(l=>l.id===e.selection?.layer),source=current?.kind==='vector'?sources.get(current.id):null;
    const input=gisInputPolicy({fingerDrawing:()=>this.fingerDrawing,editing:()=>Boolean(source&&current&&!current.locked&&this.tool!=='select')});
    const notice=gisEditNotice(this.tool,current);gisUI(e).notice=notice;if(notice&&!e.nativeChrome)e.status(notice,true);
    const saved=e.liveView??e.state.view,view=new View({...gis2DViewOptions,projection,center:transformPosition(saved.center??[0,20],'EPSG:4326',projection),zoom:saved.zoom??2}),map=this.map=new Map({target:surface,layers,view,controls:[],interactions:gisNavigationInteractions(input)});this.mapState=e.state;
    const grid=gisGraticule();grid.setMap(map);this.resources.push(()=>grid.setMap(null));
    const resize=()=>{if(generation!==this.generation)return;map.updateSize();};const observer=new ResizeObserver(resize);observer.observe(surface);this.resources.push(()=>observer.disconnect());
    map.on('moveend',()=>this.captureView());map.on('pointermove',event=>{if(event.dragging)return;const p=event.coordinate;e.status(`${p[0].toFixed(projection==='EPSG:4326'?5:2)}, ${p[1].toFixed(projection==='EPSG:4326'?5:2)}`);});
    const button=(id,label,handler)=>{if(e.nativeChrome)return;tools.append(element('button',{text:label,class:this.tool===id?'active':'',onclick:handler??(()=>{this.tool=id;this.render().catch(error=>e.status(error.message,true));})}));};
    for(const [id,label]of [['select',t('选择','Select')],['Point',t('点','Point')],['LineString',t('线','Line')],['Polygon',t('面','Polygon')],['modify',t('节点','Vertices')],['translate',t('移动','Move')]])button(id,label);
    button('multi',this.multiselect?t('多选：开','Multi: on'):t('多选','Multi'),()=>{this.multiselect=!this.multiselect;this.render().catch(error=>e.status(error.message,true));});
    button('snap',this.snapping?t('捕捉：开','Snap: on'):t('捕捉：关','Snap: off'),()=>{this.snapping=!this.snapping;this.render().catch(error=>e.status(error.message,true));});
    button('fingerDrawing',this.fingerDrawing?t('手指绘图：开','Finger drawing: on'):t('手指绘图：关','Finger drawing: off'),()=>e.perform('gis.ui.options',{fingerDrawing:!this.fingerDrawing}).catch(()=>{}));
    button('fit',t('缩放至图层','Fit layer'),()=>{if(source&&!source.isEmpty())view.fit(source.getExtent(),{padding:[30,30,30,30],maxZoom:18});else if(current?.bounds)view.fit(projectedBounds(current.bounds,current.kind==='tiles'?'EPSG:4326':current.crs,projection),{padding:[20,20,20,20]});});
    if(this.tool==='select')map.on('singleclick',event=>{if(!input.click(event))return;let hit;map.forEachFeatureAtPixel(event.pixel,f=>{if(!hit&&f.get('_floeLayer'))hit=f;},{hitTolerance:12});if(hit){const id=hit.getId(),layer=hit.get('_floeLayer'),previous=e.selection?.layer===layer?e.selection.features:[],ids=this.multiselect||event.originalEvent.shiftKey?(previous.map(String).includes(String(id))?previous.filter(v=>String(v)!==String(id)):[...previous,id]):[id];this.chooseSelection({layer,features:ids});}else if(!this.multiselect){if(e.state.layers.find(l=>l.id===e.selection?.layer)?.kind==='vector')this.chooseSelection({layer:e.selection?.layer,features:[]});}});
    if(source&&current&&!current.locked){
      const toChange=features=>features.map(f=>({layer:current.id,feature:f.getId(),geometry:format.writeGeometryObject(f.getGeometry())})).map(c=>({...c,geometry:transformGeometry(c.geometry,projection,current.crs)})),commit=features=>e.perform('feature.geometries',{changes:toChange(features)}).then(()=>this.editCommitted()).catch(error=>this.editFailure(error));
      if(['Point','LineString','Polygon'].includes(this.tool)){
        const draw=this.draw=new Draw({type:this.tool,wrapX:false,...gisDrawConditions(input)}),guard=guardGISEditInteraction(draw,input,{draw:true});const drawing=active=>{this.drawing=active;if(e.nativeChrome)e.perform('gis.ui.drawing',{active}).catch(()=>{});};draw.on('drawstart',()=>drawing(true));draw.on('drawabort',()=>drawing(false));draw.on('drawend',event=>{drawing(false);if(!guard.canCommit())return;const geometry=transformGeometry(format.writeGeometryObject(event.feature.getGeometry()),projection,current.crs);e.perform('feature.add',{layer:current.id,geometry:geometry.type,coordinates:geometry.coordinates,properties:{}}).then(()=>this.editCommitted()).catch(error=>this.editFailure(error));});map.addInteraction(draw);if(this.tool!=='Point')button('finish',t('完成绘制','Finish drawing'),()=>draw.finishDrawing());button('abort',t('取消绘制','Cancel drawing'),()=>draw.abortDrawing());
      }else if(this.tool==='modify'){
        const ids=new Set((e.selection?.features??[]).map(String)),features=source.getFeatures().filter(f=>!ids.size||ids.has(String(f.getId()))),modify=this.modify=new Modify({features:new Collection(features),pixelTolerance:14,...gisModifyConditions(input)}),guard=guardGISEditInteraction(modify,input,{start:'modifystart',end:'modifyend'});modify.on('modifyend',event=>{if(guard.canCommit())commit(event.features.getArray());});map.addInteraction(modify);
        button('insertVertex',t('插入节点','Insert vertex'),()=>{this.vertexAction='insert';e.status(t('点按线段插入节点。','Tap a segment to insert a vertex.'));});button('removeVertex',t('删除节点','Delete vertex'),()=>{this.vertexAction='delete';e.status(t('点按要删除的节点。','Tap the vertex to delete.'));});map.on('singleclick',event=>{if(gisVertexClick(modify,input,event,this.vertexAction,()=>commit(features)))this.vertexAction=null;});
      }else if(this.tool==='translate'){
        const ids=new Set((e.selection?.features??[]).map(String)),selected=source.getFeatures().filter(f=>ids.has(String(f.getId()))),translate=new Translate({...(selected.length?{features:new Collection(selected)}:{filter:f=>f.get('_floeLayer')===current.id}),hitTolerance:12,...gisTranslateConditions(input)}),guard=guardGISEditInteraction(translate,input,{start:'translatestart',end:'translateend'});translate.on('translatestart',event=>{this.chooseSelection({layer:current.id,features:event.features.getArray().map(f=>f.getId())});});translate.on('translateend',event=>{if(guard.canCommit())commit(event.features.getArray());});map.addInteraction(translate);
      }
      if(this.snapping)for(const [id,snapSource]of sources)if(e.state.layers.find(l=>l.id===id)?.visible)map.addInteraction(new Snap({source:snapSource,pixelTolerance:14}));
    }
    if(!e.nativeChrome&&!e.state.layers.length)surface.append(element('div',{class:'empty'},element('h2',{text:t('开始编辑地图','Start a map')}),element('p',{text:t('导入地理数据、创建图层，或打开包含矢量与地形的样例。','Import geographic data, create a layer, or open a sample with vectors and terrain.')}),element('button',{text:t('打开样例','Open sample'),onclick:()=>e.perform('project.sample').catch(()=>{})})));
    requestAnimationFrame(()=>{if(generation!==this.generation)return;map.updateSize();if(saved.extent&&(saved.fit||saved.extentCRS&&saved.extentCRS!==projection))view.fit(projectedBounds(saved.extent,saved.extentCRS??'EPSG:3857',projection),{padding:[0,0,0,0]});this.captureView();});
  }
  table(){
    const e=this.e,layer=e.state.layers.find(l=>l.id===e.selection?.layer&&l.kind==='vector');if(!layer){this.surface.append(element('div',{class:'empty',text:t('选择一个矢量图层。','Choose a vector layer.')}));return;}
    const ids=new Set((e.selection?.features??[]).map(String)),fields=[...new Set([...(layer.fields??[]).map(f=>f.name),...layer.data.features.flatMap(f=>Object.keys(f.properties))])];
    const controls=element('div',{class:'row'},element('input',{type:'search',value:this.filter,placeholder:t('筛选属性','Filter attributes'),'aria-label':t('筛选属性','Filter attributes'),onchange:event=>{this.filter=event.target.value;this.page=0;this.render().catch(()=>{});}}),element('label',{},element('input',{type:'checkbox',checked:this.onlySelected,onchange:event=>{this.onlySelected=event.target.checked;this.page=0;this.render().catch(()=>{});}}),element('span',{text:t('只看选区','Selection only')})),element('button',{text:t('管理字段','Manage fields'),onclick:()=>e.showAction(e.command('field.edit'),{layer:layer.id})}));
    let features=layer.data.features.filter(f=>(!this.onlySelected||ids.has(String(f.id)))&&(!this.filter||JSON.stringify(f.properties).toLocaleLowerCase().includes(this.filter.toLocaleLowerCase())));if(this.sort)features=[...features].sort((a,b)=>String(a.properties[this.sort]??'').localeCompare(String(b.properties[this.sort]??''),undefined,{numeric:true})*(this.sortDescending?-1:1));
    const pageSize=100;this.page=Math.max(0,Math.min(this.page,Math.ceil(features.length/pageSize)-1));const start=this.page*pageSize,table=element('table',{class:'data-table'},element('thead',{},element('tr',{},element('th',{text:t('选择','Select')}),element('th',{text:'ID'}),...fields.map(key=>element('th',{},element('button',{text:key+(this.sort===key?(this.sortDescending?' ↓':' ↑'):''),onclick:()=>{this.sortDescending=this.sort===key?!this.sortDescending:false;this.sort=key;this.render().catch(()=>{});}})))))),body=element('tbody');
    for(const feature of features.slice(start,start+pageSize)){const row=element('tr',{},element('td',{},element('input',{type:'checkbox',checked:ids.has(String(feature.id)),onchange:event=>{const chosen=new Set((e.selection?.features??[]).map(String));if(event.target.checked)chosen.add(String(feature.id));else chosen.delete(String(feature.id));e.selection={layer:layer.id,features:[...chosen]};this.inspector();}})),element('td',{text:String(feature.id)}));for(const key of fields){const value=feature.properties[key],input=element('input',{value:editorValue(layer,key,value),disabled:layer.locked,onchange:event=>e.perform('attribute.set',{layer:layer.id,feature:feature.id,field:key,value:event.target.value}).catch(()=>{})});row.append(element('td',{},input));}body.append(row);}table.append(body);
    this.surface.style.overflow='auto';this.surface.append(controls,element('div',{class:'row'},element('button',{text:t('上一页','Previous'),disabled:this.page===0,onclick:()=>{this.page--;this.render().catch(()=>{});}}),element('span',{text:`${features.length?start+1:0}–${Math.min(features.length,start+pageSize)} / ${features.length}`}),element('button',{text:t('下一页','Next'),disabled:start+pageSize>=features.length,onclick:()=>{this.page++;this.render().catch(()=>{});}})),table);
  }
  terrain(){
    const e=this.e,layer=e.state.layers.find(l=>l.id===e.selection?.layer&&l.kind==='raster')??e.state.layers.find(l=>l.kind==='raster');if(!layer){this.surface.append(element('div',{class:'empty',text:t('导入或选择一个 DEM 栅格。','Import or select a DEM raster.')}));return;}
    const statsCheck=rasterStatistics(layer);if(!statsCheck.count){this.surface.append(element('p',{text:t('DEM 没有有效高程。','The DEM has no valid elevations.')}));return;}
    const width=Math.max(2,Math.min(160,layer.width)),height=Math.max(2,Math.min(160,layer.height)),center=[(layer.bounds[0]+layer.bounds[2])/2,(layer.bounds[1]+layer.bounds[3])/2],a=proj4(layer.crs,'EPSG:4326',[layer.bounds[0],center[1]]),b=proj4(layer.crs,'EPSG:4326',[layer.bounds[2],center[1]]),c=proj4(layer.crs,'EPSG:4326',[center[0],layer.bounds[1]]),d=proj4(layer.crs,'EPSG:4326',[center[0],layer.bounds[3]]),metersX=turf.distance(a,b,{units:'meters'}),metersY=turf.distance(c,d,{units:'meters'}),stats=rasterStatistics(layer);
    const scene=new THREE.Scene();scene.background=new THREE.Color('#eaf0f6');const renderer=new THREE.WebGLRenderer({antialias:true,preserveDrawingBuffer:true});renderer.setPixelRatio(Math.min(devicePixelRatio,2));this.surface.append(renderer.domElement);
    const camera=new THREE.PerspectiveCamera(45,1,.1,Math.max(metersX,metersY)*30);camera.position.set(metersX*.7,Math.max(metersX,metersY)*.9,metersY*.8);
    const geometry=new THREE.PlaneGeometry(metersX,metersY,width-1,height-1);geometry.rotateX(-Math.PI/2);const positions=geometry.getAttribute('position'),colors=new Float32Array(width*height*3);
    for(let row=0;row<height;row++)for(let col=0;col<width;col++){const i=row*width+col,x=layer.bounds[0]+(.5+col/(width-1)*(layer.width-1))/layer.width*(layer.bounds[2]-layer.bounds[0]),y=layer.bounds[3]-(.5+row/(height-1)*(layer.height-1))/layer.height*(layer.bounds[3]-layer.bounds[1]),value=gridSample(layer,x,y,0,'bilinear'),z=value===layer.nodata?stats.min:value;positions.setY(i,(z-stats.mean)*this.terrainFactor);const color=new THREE.Color().setHSL(.35-(z-stats.min)/(stats.max-stats.min||1)*.3,.5,.48);colors.set([color.r,color.g,color.b],i*3);}
    geometry.setAttribute('color',new THREE.BufferAttribute(colors,3));geometry.computeVertexNormals();const material=new THREE.MeshStandardMaterial({vertexColors:true,side:THREE.DoubleSide,roughness:.95}),mesh=new THREE.Mesh(geometry,material);scene.add(mesh);scene.add(new THREE.AmbientLight(0xffffff,1));const light=new THREE.DirectionalLight(0xffffff,2);light.position.set(-metersX,metersX,metersY);scene.add(light);const controls=new OrbitControls(camera,renderer.domElement);controls.target.set(0,0,0);controls.update();
    const resize=()=>{const w=this.surface.clientWidth,h=Math.max(350,this.surface.clientHeight);renderer.setSize(w,h);camera.aspect=w/h;camera.updateProjectionMatrix();};resize();const observer=new ResizeObserver(resize);observer.observe(this.surface);let stopped=false,frame;const animate=()=>{if(stopped)return;frame=requestAnimationFrame(animate);controls.update();renderer.render(scene,camera);};animate();
    this.disposeTerrain=()=>{stopped=true;cancelAnimationFrame(frame);observer.disconnect();controls.dispose();geometry.dispose();material.dispose();renderer.dispose();};
    if(!e.nativeChrome)e.inspector.append(element('h3',{text:t('高程夸大','Elevation exaggeration')}),element('input',{type:'range',min:0.1,max:20,step:.1,value:this.terrainFactor,'aria-label':t('高程夸大','Elevation exaggeration'),onchange:event=>{this.terrainFactor=Number(event.target.value);this.render().catch(error=>e.status(error.message,true));}}));
  }
  async layout(generation){const surface=this.surface,svg=await makeMapSVG(this.e);if(generation===this.generation){surface.innerHTML=svg;surface.style.overflow='auto';}}
}
export function layoutExtent(e,width,height,viewOverride=null,layoutOverride=null){
  const projection=defineCRS(e.state.crs),view=viewOverride??e.liveView??e.state.view,layout=layoutOverride??e.state.layout,center=transformPosition(view.center??[0,20],'EPSG:4326',projection),frameWidth=width-100,frameHeight=height-150;
  let extent;if(view.extent?.length===4&&view.extent.every(Number.isFinite))extent=projectedBounds(view.extent,view.extentCRS??'EPSG:3857',projection);
  else{const resolution=2*WEB_HALF/(256*2**(view.zoom??2)),web=transformPosition(view.center??[0,20],'EPSG:4326','EPSG:3857');extent=projectedBounds([web[0]-resolution*frameWidth/2,web[1]-resolution*frameHeight/2,web[0]+resolution*frameWidth/2,web[1]+resolution*frameHeight/2],'EPSG:3857',projection);}
  let cx=(extent[0]+extent[2])/2,cy=(extent[1]+extent[3])/2,dx=extent[2]-extent[0],dy=extent[3]-extent[1];
  if(!(dx>0&&dy>0))throw new Error('Choose a nonempty map extent');
  if(layout?.scaleDenominator>0){const page=paperSize(layout),probe=Math.max(dx/10000,projection==='EPSG:4326'?.00001:1),a=transformPosition([cx,cy],projection,'EPSG:4326'),b=transformPosition([cx+probe,cy],projection,'EPSG:4326'),metersPerUnit=turf.distance(a,b,{units:'meters'})/probe;if(!(metersPerUnit>0))throw new Error('Unable to calculate scale at this position');dx=layout.scaleDenominator*(page[0]*frameWidth/width/1000)/metersPerUnit;dy=dx*frameHeight/frameWidth;}
  else if(dx/dy>frameWidth/frameHeight)dy=dx*frameHeight/frameWidth;else dx=dy*frameWidth/frameHeight;
  return {projection,extent:[cx-dx/2,cy-dy/2,cx+dx/2,cy+dy/2]};
}
async function printedTiles(layer,extent,projection,width,height,zoom){
  const SQL=await sql(),db=new SQL.Database(from64(layer.base64));
  try{
    const z=Math.max(Number(layer.metadata.minzoom??0),Math.min(Number(layer.metadata.maxzoom??22),Math.round(zoom??10))),n=2**z,web=projectedBounds(extent,projection,'EPSG:3857'),x0=Math.max(0,Math.floor((web[0]+WEB_HALF)/(2*WEB_HALF)*n)),x1=Math.min(n-1,Math.floor((web[2]+WEB_HALF)/(2*WEB_HALF)*n)),y0=Math.max(0,Math.floor((WEB_HALF-web[3])/(2*WEB_HALF)*n)),y1=Math.min(n-1,Math.floor((WEB_HALF-web[1])/(2*WEB_HALF)*n));
    const statement=db.prepare('SELECT tile_column,tile_row,tile_data FROM tiles WHERE zoom_level=? AND tile_column BETWEEN ? AND ? AND tile_row BETWEEN ? AND ?');statement.bind([z,x0,x1,n-y1-1,n-y0-1]);const tiles=new globalThis.Map();
    try{while(statement.step()){const [x,row,bytes]=statement.get(),image=await readImage(bytes,'tile.png');tiles.set(x+','+(n-row-1),image);if(tiles.size>4096)throw new Error('Choose a smaller map extent for tile export');}}finally{statement.free();}
    const pixels=new Uint8Array(width*height*4);for(let row=0;row<height;row++){if(row%32===0)await new Promise(resolve=>setTimeout(resolve,0));for(let col=0;col<width;col++){const p=transformPosition([extent[0]+(col+.5)/width*(extent[2]-extent[0]),extent[3]-(row+.5)/height*(extent[3]-extent[1])],projection,'EPSG:3857'),tx=(p[0]+WEB_HALF)/(2*WEB_HALF)*n,ty=(WEB_HALF-p[1])/(2*WEB_HALF)*n,x=Math.floor(tx),y=Math.floor(ty),tile=tiles.get(x+','+y);if(tile){const c=Math.min(tile.width-1,Math.max(0,Math.floor((tx-x)*tile.width))),r=Math.min(tile.height-1,Math.max(0,Math.floor((ty-y)*tile.height))),i=r*tile.width+c;pixels.set(tile.bands.map(b=>b[i]),(row*width+col)*4);}}}return encodePNG(pixels,width,height);
  }finally{db.close();}
}
// Shared per-layer drawing for the print layout and the live observation:
// identical stack order, symbology and opacity. A non-null selection highlights
// the selected vector features exactly like the interactive map; print passes null.
async function drawStackSVG(stack,{projection,extent,point,left,top,w,h,zoom,selection=null}){
  const pathFor=coordinates=>coordinates.map((c,i)=>`${i?'L':'M'}${point(c).map(v=>v.toFixed(3)).join(' ')}`).join('');
  let content='';
  for(const layer of stack){
    if(layer.kind==='raster'||layer.kind==='tiles'){
      const rw=Math.max(1,Math.round(w)),rh=Math.max(1,Math.round(h));let png;
      if(layer.kind==='raster'){const warped=await resampleRaster(layer,{width:rw,height:rh,bounds:extent,crs:projection,method:layer.style?.palette==='classes'?'nearest':'bilinear'});png=encodePNG(rasterRGBA(warped),rw,rh);}
      else png=await printedTiles(layer,extent,projection,rw,rh,zoom);
      content+=`<image x="${left}" y="${top}" width="${w}" height="${h}" href="data:image/png;base64,${bytes64(png)}" opacity="${layer.opacity}"/>`;continue;
    }if(layer.kind!=='vector')continue;
    const highlighted=selection&&selection.layerID===layer.id?selection.ids:null;
    content+=`<g opacity="${layer.opacity}">`;for(const feature of layer.data.features){if(!feature.geometry)continue;const geometry=transformGeometry(unwrapGeometry(transformGeometry(feature.geometry,layer.crs,'EPSG:4326')),'EPSG:4326',projection),color=escapeXML(vectorColor(layer,feature.properties)),highlight=Boolean(highlighted?.has(String(feature.id))),lineWidth=Math.max(0,finite(layer.style?.width,2))+(highlight?2:0),fill=highlight?'#ffb22b66':vectorFill(layer,color);let anchor;
      const draw=g=>{if(!g)return;if(g.type==='Point'){const p=point(g.coordinates);anchor=p;content+=`<circle cx="${p[0]}" cy="${p[1]}" r="${Math.max(1,finite(layer.style?.radius,5))+(highlight?2:0)}" fill="${highlight?'#ffb22b':color}" stroke="${highlight?'#ffb22b':'white'}" stroke-width="2"/>`;}else if(g.type==='LineString'){content+=`<path d="${pathFor(g.coordinates)}" fill="none" stroke="${highlight?'#e28a00':color}" stroke-width="${lineWidth}"/>`;anchor=point(g.coordinates[Math.floor(g.coordinates.length/2)]);}else if(g.type==='Polygon'){content+=`<path d="${g.coordinates.map(r=>pathFor(r)+'Z').join('')}" fill="${escapeXML(fill)}" fill-rule="evenodd" stroke="${highlight?'#e28a00':color}" stroke-width="${lineWidth}"/>`;anchor=point(turf.pointOnFeature({type:'Feature',geometry:g,properties:{}}).geometry.coordinates);}else if(g.type==='GeometryCollection')g.geometries.forEach(draw);else {const type={MultiPoint:'Point',MultiLineString:'LineString',MultiPolygon:'Polygon'}[g.type];g.coordinates.forEach(c=>draw({type,coordinates:c}));}};draw(geometry);
      if(anchor&&layer.style?.label)content+=`<text x="${anchor[0]+8}" y="${anchor[1]-8}" font-family="sans-serif" font-size="13" fill="#20252e" stroke="white" stroke-width="3" paint-order="stroke">${escapeXML(feature.properties[layer.style.label]??'')}</text>`;
    }content+='</g>';
  }
  return content;
}
export async function makeMapSVG(e,{width,height,layers=null,view=null,layout:layoutOverride=null}={}) {
  const layout=layoutOverride??e.state.layout??{},page=paperSize(layout);width=Math.round(width??page[0]*96/25.4);height=Math.round(height??page[1]*96/25.4);if(!Number.isFinite(width)||!Number.isFinite(height)||width<200||height<200||width*height>16_777_216)throw new Error('Choose a map size from 200 pixels and up to 16.7 million pixels');
  const {projection,extent}=layoutExtent(e,width,height,view,layout),left=50,top=80,w=width-100,h=height-150,cx=(extent[0]+extent[2])/2,world=projection==='EPSG:3857'?WEB_HALF*2:projection==='EPSG:4326'?360:null;
  // An explicit stack renders exactly those layers; the default stack is the
  // project's visible layers in draw order.
  const stack=(Array.isArray(layers)?layers:e.state.layers).filter(layer=>Array.isArray(layers)||layer.visible);
  const point=c=>{const p=c.slice(0,2);if(world){while(p[0]-cx>world/2)p[0]-=world;while(p[0]-cx< -world/2)p[0]+=world;}return [left+(p[0]-extent[0])/(extent[2]-extent[0])*w,top+h-(p[1]-extent[1])/(extent[3]-extent[1])*h];};
  let content=`<defs><clipPath id="map-clip"><rect x="${left}" y="${top}" width="${w}" height="${h}"/></clipPath></defs><rect width="100%" height="100%" fill="white"/><text x="50" y="44" font-size="26" font-family="sans-serif">${escapeXML(layout.title||e.state.title)}</text><g clip-path="url(#map-clip)"><rect x="${left}" y="${top}" width="${w}" height="${h}" fill="#f3f7fa"/>`;
  content+=await drawStackSVG(stack,{projection,extent,point,left,top,w,h,zoom:e.liveView?.zoom??e.state.view.zoom});
  for(const annotation of layout.annotations??[]){const p=point(transformPosition([annotation.x,annotation.y],annotation.crs??'EPSG:4326',projection));content+=`<text x="${p[0]}" y="${p[1]}" font-family="sans-serif" font-size="${Math.max(8,Math.min(72,finite(annotation.size,16)))}" fill="#20252e" stroke="white" stroke-width="3" paint-order="stroke">${escapeXML(annotation.text)}</text>`;}
  content+='</g>';
  if(layout.north!==false){const center=transformPosition([cx,(extent[1]+extent[3])/2],projection,'EPSG:4326'),north=transformPosition([center[0],Math.min(89.99,center[1]+.001)],'EPSG:4326',projection),p=point([cx,(extent[1]+extent[3])/2]),q=point(north),angle=Math.atan2(q[0]-p[0],p[1]-q[1])*180/Math.PI;content+=`<g transform="translate(${width-90},105) rotate(${angle})"><path d="M0 0L-10 35L0 27L10 35Z" fill="#20252e"/><text x="0" y="-8" text-anchor="middle" font-size="16">N</text></g>`;}
  if(layout.scale!==false){const cy=(extent[1]+extent[3])/2,a=transformPosition([extent[0],cy],projection,'EPSG:4326'),b=transformPosition([extent[0]+(extent[2]-extent[0])*150/w,cy],projection,'EPSG:4326'),meters=turf.distance(a,b,{units:'meters'});content+=`<path d="M65 ${height-45}h150m-150 -5v10m150 -10v10" stroke="#20252e" stroke-width="2"/><text x="65" y="${height-57}" font-size="13" font-family="sans-serif">${meters>=1000?(meters/1000).toFixed(2)+' km':meters.toFixed(0)+' m'}</text>`;}
  if(layout.legend!==false){let y=110;for(const layer of stack){const entries=legendEntries(layer);for(const item of entries){if(y>height-90){content+=`<text x="85" y="${y}" font-size="13">…</text>`;break;}content+=`<rect x="65" y="${y-9}" width="14" height="10" fill="${escapeXML(item.color)}"/><text x="85" y="${y}" font-family="sans-serif" font-size="13" fill="#20252e">${escapeXML(layer.style?.mode==='single'||layer.kind!=='vector'?item.label:layer.name+' · '+item.label)}</text>`;y+=22;}}}
  return `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 ${width} ${height}" width="${width}" height="${height}" data-crs="${escapeXML(projection)}" data-extent="${extent.join(',')}">${content}</svg>`;
}
// The ACTUAL current viewport for AI observation: the frozen live/saved view
// extent fitted to the requested frame. Unlike the print layout there is no
// scale denominator, margins, title, legend or north arrow — only the real
// visible extent, stack order and symbology the user sees.
export function viewportExtent(e,width,height,view){
  const projection=defineCRS(e.state.crs);
  let extent;if(view.extent?.length===4&&view.extent.every(Number.isFinite))extent=projectedBounds(view.extent,view.extentCRS??'EPSG:3857',projection);
  else{const resolution=2*WEB_HALF/(256*2**(view.zoom??2)),web=transformPosition(view.center??[0,20],'EPSG:4326','EPSG:3857');extent=projectedBounds([web[0]-resolution*width/2,web[1]-resolution*height/2,web[0]+resolution*width/2,web[1]+resolution*height/2],'EPSG:3857',projection);}
  let cx=(extent[0]+extent[2])/2,cy=(extent[1]+extent[3])/2,dx=extent[2]-extent[0],dy=extent[3]-extent[1];
  if(!(dx>0&&dy>0))throw new Error(t('地图范围为空，无法观察。','The map extent is empty; there is nothing to observe.'));
  if(dx/dy>width/height)dy=dx*height/width;else dx=dy*width/height;
  return {projection,extent:[cx-dx/2,cy-dy/2,cx+dx/2,cy+dy/2]};
}
export async function makeViewportMapSVG(e,{width,height,layers=null,view=null,selection=null}={}) {
  width=Math.round(width??1024);height=Math.round(height??768);if(!Number.isFinite(width)||!Number.isFinite(height)||width<200||height<200||width*height>16_777_216)throw new Error('Choose a map size from 200 pixels and up to 16.7 million pixels');
  const frozen=view??e.liveView??e.state.view,{projection,extent}=viewportExtent(e,width,height,frozen),cx=(extent[0]+extent[2])/2,world=projection==='EPSG:3857'?WEB_HALF*2:projection==='EPSG:4326'?360:null;
  const stack=(Array.isArray(layers)?layers:e.state.layers).filter(layer=>Array.isArray(layers)||layer.visible);
  const point=c=>{const p=c.slice(0,2);if(world){while(p[0]-cx>world/2)p[0]-=world;while(p[0]-cx< -world/2)p[0]+=world;}return [(p[0]-extent[0])/(extent[2]-extent[0])*width,height-(p[1]-extent[1])/(extent[3]-extent[1])*height];};
  const content=`<rect width="100%" height="100%" fill="#f3f7fa"/>`+await drawStackSVG(stack,{projection,extent,point,left:0,top:0,w:width,h:height,zoom:frozen.zoom??2,selection});
  return {svg:`<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 ${width} ${height}" width="${width}" height="${height}" data-crs="${escapeXML(projection)}" data-extent="${extent.join(',')}">${content}</svg>`,extent,projection};
}
// One bounded, revision-bound map observation of the ACTUAL viewport. The
// command freezes revision, view, stack and selection at the command boundary,
// re-verifies the document is untouched after the rasterizing awaits, and only
// then labels the render with that exact revision — never a stale image wearing
// a newer revision or fresher layer metadata.
export const OBSERVE_IMAGE_BUDGET=288*1024;
export function mapObservationEvidence(e,stack,selection=e.selection){
  const features=selection?.features??[];
  return {layers:stack.map(layer=>layerEvidence(layer,e.state.layers.indexOf(layer))),
    selection:{layerID:selection?.layer??null,featureIDs:features.slice(0,64).map(String),count:features.length}};
}
async function rasterizeMapObservation(svg,width,height,signal){
  if(typeof document==='undefined'||typeof Image==='undefined'||typeof URL==='undefined'||!URL.createObjectURL)throw new Error(t('当前环境无法渲染地图图像。','This environment cannot render the map image.'));
  const url=URL.createObjectURL(new Blob([svg],{type:'image/svg+xml'}));
  try{
    const image=await new Promise((resolve,reject)=>{const img=new Image();img.onload=()=>resolve(img);img.onerror=()=>reject(new Error(t('无法渲染地图图像。','Unable to render the map image.')));img.src=url;});
    for(let scale=1;;scale*=0.7){
      if(signal?.aborted)throw new Error(t('已取消。','Cancelled.'));
      const pixelWidth=Math.max(1,Math.round(width*scale)),pixelHeight=Math.max(1,Math.round(height*scale));
      const canvas=document.createElement('canvas');canvas.width=pixelWidth;canvas.height=pixelHeight;
      canvas.getContext('2d').drawImage(image,0,0,pixelWidth,pixelHeight);
      const blob=await new Promise(resolve=>canvas.toBlob(resolve,'image/png'));
      if(!blob)throw new Error(t('无法编码地图图像。','Unable to encode the map image.'));
      // Hard budget: only an in-budget PNG returns, at its ACTUAL pixel size.
      // Reaching the smallest usable size still over budget fails explicitly.
      if(blob.size<=OBSERVE_IMAGE_BUDGET)return {mediaType:'image/png',base64:bytes64(new Uint8Array(await blob.arrayBuffer())),pixelWidth,pixelHeight};
      if(pixelWidth<=480)throw new Error(t('地图图像超过大小预算，且已缩至最小可用尺寸。','The map image exceeds the size budget at the smallest usable size.'));
    }
  }finally{URL.revokeObjectURL(url);}
}
export function registerViewCommands(e){
  // Read-only visual observation for the model: the actual current viewport at
  // the frozen revision, never a title-based guess about overlap.
  e.register({id:'project.observe',title:t('观察当前地图','Observe the current map'),group:t('查询','Query'),access:'read',fields:[field('layer',t('只看单个图层（可留空）','Only this layer (optional)'),'select',{options:layerOptions}),field('width',t('宽度（像素）','Width (pixels)'),'number',{default:1024,min:200,max:1600}),field('height',t('高度（像素）','Height (pixels)'),'number',{default:768,min:200,max:1600})]},async(a,signal)=>{
    const width=Math.max(200,Math.min(1600,Math.trunc(finite(a.width,1024)))),height=Math.max(200,Math.min(1600,Math.trunc(finite(a.height,768)))),single=a.layer?getLayer(e,a.layer):null;
    // Freeze revision, view, stack and selection at the real command boundary;
    // the rasterizing awaits below never re-read them, and the tail re-verifies
    // the document is untouched before this render may carry that revision.
    const revision=e.revision,view=clone(e.liveView??e.state.view),selection=clone(e.selection??null),layerCount=e.state.layers.length,stack=(single?[single]:e.state.layers.filter(l=>l.visible)).slice(),indexes=stack.map(layer=>e.state.layers.indexOf(layer));
    const rendered=await makeViewportMapSVG(e,{width,height,layers:stack,view,selection:selection?.layer?{layerID:selection.layer,ids:new Set((selection.features??[]).map(String))}:null});
    const image=await rasterizeMapObservation(rendered.svg,width,height,signal);
    if(e.revision!==revision||e.state.layers.length!==layerCount||stack.some((layer,index)=>e.state.layers[indexes[index]]!==layer))throw new Error(t('观察期间地图已改变，请重新观察。','The map changed during observation. Observe again.'));
    return {revision,crs:rendered.projection,extent:rendered.extent,width:image.pixelWidth,height:image.pixelHeight,view:{center:view.center??null,zoom:view.zoom??null},...mapObservationEvidence(e,stack,selection),image:{mediaType:image.mediaType,base64:image.base64}};
  });
  e.register({id:'raster.style',title:t('栅格样式','Raster style'),group:t('栅格与地形','Raster & terrain'),access:'edit',fields:[layerField(),field('palette',t('色带','Palette'),'select',{options:['terrain','gray','classes','rgb'],default:'terrain'}),field('band',t('波段索引（从0起）','Band index (from 0)'),'number',{default:0,min:0}),field('min',t('显示最小值（可留空）','Display minimum (optional)')),field('max',t('显示最大值（可留空）','Display maximum (optional)'))]},a=>{const layer=editable(getLayer(e,a.layer,'raster')),min=a.min===''||a.min===undefined?null:Number(a.min),max=a.max===''||a.max===undefined?null:Number(a.max);if(min!==null&&!Number.isFinite(min)||max!==null&&!Number.isFinite(max)||min!==null&&max!==null&&min>=max)throw new Error('Choose a valid display range');layer.style={...layer.style,palette:a.palette,band:Math.max(0,Math.min(layer.bands.length-1,Math.trunc(finite(a.band)))),min,max};});
  e.register({id:'layout.settings',title:t('制图设置','Map layout'),group:t('制图','Layout'),access:'edit',fields:[field('title',t('标题','Title')),field('paper',t('纸张','Paper'),'select',{options:['A4','A3','Letter'],default:'A4'}),field('orientation',t('方向','Orientation'),'select',{options:['landscape','portrait'],default:'landscape'}),field('scaleDenominator',t('固定比例尺分母（0为适合范围）','Fixed scale denominator (0 fits extent)'),'number',{default:0,min:0}),field('legend',t('图例','Legend'),'checkbox',{default:true}),field('north',t('指北针','North arrow'),'checkbox',{default:true}),field('scale',t('比例尺','Scale bar'),'checkbox',{default:true})]},a=>{e.state.layout={...e.state.layout,...a};});
  e.register({id:'layout.annotation',title:t('添加地图标注','Add map annotation'),group:t('制图','Layout'),access:'edit',fields:[field('text',t('文字','Text')),field('x',t('经度','Longitude'),'number'),field('y',t('纬度','Latitude'),'number'),field('size',t('字号','Font size'),'number',{default:16,min:8,max:72})]},a=>{e.state.layout.annotations??=[];e.state.layout.annotations.push({text:String(a.text),x:finite(a.x),y:finite(a.y),size:finite(a.size,16),crs:'EPSG:4326'});return {count:e.state.layout.annotations.length};});
  e.register({id:'layout.clearAnnotations',title:t('清除地图标注','Clear map annotations'),group:t('制图','Layout'),access:'edit',fields:[]},()=>{e.state.layout.annotations=[];});
}
