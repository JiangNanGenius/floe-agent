// SPDX-License-Identifier: MPL-2.0
import jsts from '@turf/jsts';
import { clone, t, finite, uid, required } from '../../FloeHeavyEditorSupport/Web/runtime.js';
import { turf, proj4, getLayer, getFeature, editable, featureCollection, vectorLayer, analysisLayer, inGeographic, inferFields, layerField, field, transformGeometry, rasterLayer, gridLocation, gridSample, defineCRS, selectedFeatures, validateGeometry, propertyName, projectedBounds, transformPosition } from './model.js';
const tick=()=>new Promise(resolve=>setTimeout(resolve,0));
const check=signal=>{if(signal?.aborted)throw new Error(t('已取消。','Cancelled.'));};
function selectedGeographic(e,layer){const ids=new Set((e.selection?.layer===layer.id?e.selection.features:[]).map(String));const fc=inGeographic(layer);return featureCollection(fc.features.filter(f=>f.geometry&&(!ids.size||ids.has(String(f.id)))));}
function publishRaster(e,layer){e.state.layers.push(layer);e.selection={layer:layer.id,features:[]};return {layerID:layer.id};}
export function geometryDistanceMeters(a,b){if(!a.geometry||!b.geometry)return null;if(turf.booleanIntersects(a,b))return 0;const ap=[],bp=[],as=[],bs=[];turf.coordEach(a,c=>ap.push(c));turf.coordEach(b,c=>bp.push(c));turf.segmentEach(a,s=>as.push(s));turf.segmentEach(b,s=>bs.push(s));let distance=Infinity;for(const p of ap){for(const q of bp)distance=Math.min(distance,turf.distance(p,q,{units:'meters'}));for(const s of bs)distance=Math.min(distance,turf.pointToLineDistance(p,s,{units:'meters'}));}for(const p of bp)for(const s of as)distance=Math.min(distance,turf.pointToLineDistance(p,s,{units:'meters'}));return Number.isFinite(distance)?distance:null;}

function polygons(collection) {const features=[];for(const f of collection.features)turf.flattenEach(f,g=>{if(g.geometry?.type==='Polygon')features.push(g);});return featureCollection(features);}
function joinedPolygon(collection){const fc=polygons(collection);if(!fc.features.length)throw new Error(t('需要面要素。','Polygon features are required.'));return fc.features.length===1?fc.features[0]:turf.union(fc);}
export function clipCollection(source,mask) {
  const output=[];
  for(const f of source.features) {
    turf.flattenEach(f,g=>{
      if(g.geometry.type==='Point'){if(turf.booleanPointInPolygon(g,mask))output.push(g);}
      else if(g.geometry.type==='Polygon'){const clipped=turf.intersect(featureCollection([g,mask]));if(clipped){clipped.properties=clone(g.properties);output.push(clipped);}}
      else if(g.geometry.type==='LineString'){
        const boundary=turf.polygonToLine(mask),cuts=turf.lineIntersect(g,boundary),split=cuts.features.length?turf.lineSplit(g,turf.multiPoint(cuts.features.map(p=>p.geometry.coordinates))):featureCollection([g]);
        for(const line of split.features){const mid=turf.along(line,turf.length(line)/2);if(turf.booleanPointInPolygon(mid,mask)){line.properties=clone(g.properties);output.push(line);}}
      }
    });
  }return featureCollection(output);
}
export function mergeLineCoordinates(lines,tolerance=1e-8) {
  const chains=lines.filter(l=>l.length>1).map(clone),near=(a,b)=>Math.abs(a[0]-b[0])<=tolerance&&Math.abs(a[1]-b[1])<=tolerance;let changed=true;
  while(changed){changed=false;outer:for(let i=0;i<chains.length;i++)for(let j=i+1;j<chains.length;j++){
    let a=chains[i],b=chains[j];if(near(a.at(-1),b[0]))a.push(...b.slice(1));
    else if(near(a.at(-1),b.at(-1)))a.push(...b.slice(0,-1).reverse());
    else if(near(a[0],b.at(-1)))a.unshift(...b.slice(0,-1));
    else if(near(a[0],b[0]))a.unshift(...b.slice(1).reverse());else continue;
    chains.splice(j,1);changed=true;break outer;
  }}return chains;
}
export function rasterStatistics(layer,band=0) {
  let count=0,sum=0,sumSquares=0,min=Infinity,max=-Infinity;
  for(const value of layer.bands[band])if(Number.isFinite(value)&&value!==layer.nodata){count++;sum+=value;sumSquares+=value*value;min=Math.min(min,value);max=Math.max(max,value);}
  return {count,noData:layer.width*layer.height-count,min:count?min:null,max:count?max:null,mean:count?sum/count:null,standardDeviation:count?Math.sqrt(Math.max(0,sumSquares/count-(sum/count)**2)):null};
}
export function compileRasterExpression(source) {
  source=String(source).trim();const tokens=[];let index=0;const re=/\s*(?:(\d*\.?\d+(?:[eE][-+]?\d+)?)|([A-Za-z][A-Za-z0-9_]*)|(<=|>=|==|!=|&&|\|\||[+*/^(),<>!%-]))/y;
  while(index<source.length){re.lastIndex=index;const match=re.exec(source);if(!match)throw new Error('Invalid raster expression near '+source.slice(index,index+12));tokens.push(match[1]?{number:Number(match[1])}:match[2]?{name:match[2]}:{op:match[3]});index=re.lastIndex;}
  let position=0;const peek=()=>tokens[position],take=()=>tokens[position++];
  const operations={'+':(a,b)=>a+b,'-':(a,b)=>a-b,'*':(a,b)=>a*b,'/':(a,b)=>b===0?NaN:a/b,'%':(a,b)=>a%b,'^':(a,b)=>a**b,'<':(a,b)=>Number(a<b),'>':(a,b)=>Number(a>b),'==':(a,b)=>Number(a===b),'!=':(a,b)=>Number(a!==b),'<=':(a,b)=>Number(a<=b),'>=':(a,b)=>Number(a>=b),'&&':(a,b)=>Number(Boolean(a)&&Boolean(b)),'||':(a,b)=>Number(Boolean(a)||Boolean(b))};
  const functions={abs:Math.abs,sqrt:Math.sqrt,log:Math.log,exp:Math.exp,sin:Math.sin,cos:Math.cos,min:Math.min,max:Math.max,pow:Math.pow,round:Math.round,floor:Math.floor,ceil:Math.ceil,clamp:(x,a,b)=>Math.min(b,Math.max(a,x)),where:(condition,a,b)=>condition?a:b};
  const precedence={'||':0,'&&':1,'==':2,'!=':2,'>':3,'<':3,'>=':3,'<=':3,'+':4,'-':4,'*':5,'/':5,'%':5,'^':7};
  const primary=()=>{
    const token=take();if(!token)throw new Error('Incomplete expression');if('number'in token)return ()=>token.number;
    if(token.op==='-'){const inner=parse(6);return b=>-inner(b);}if(token.op==='+')return parse(6);if(token.op==='!'){const inner=parse(6);return b=>Number(!inner(b));}
    if(token.op==='('){const expression=parse(0);if(take()?.op!==')')throw new Error('Missing closing parenthesis');return expression;}
    if(token.name){if(/^B\d+$/i.test(token.name)){const i=Number(token.name.slice(1))-1;return bands=>bands[i]??NaN;}
      if(token.name==='pi')return ()=>Math.PI;const fn=required(functions[token.name],'Unknown raster function');if(take()?.op!=='(')throw new Error('Expected function arguments');const args=[];if(peek()?.op!==')'){args.push(parse(0));while(peek()?.op===','){take();args.push(parse(0));}}if(take()?.op!==')')throw new Error('Missing closing parenthesis');return bands=>fn(...args.map(a=>a(bands)));}
    throw new Error('Invalid expression');
  };
  const parse=min=>{let left=primary();while(precedence[peek()?.op]>=min){const op=take().op,right=parse(precedence[op]+(op==='^'?0:1)),previous=left;left=b=>operations[op](previous(b),right(b));}return left;};
  const expression=parse(0);if(position!==tokens.length)throw new Error('Unexpected expression suffix');return expression;
}
export async function resampleRaster(source,{width,height,bounds=source.bounds,crs=source.crs,method='bilinear',name=source.name},signal) {
  width=Math.trunc(width);height=Math.trunc(height);if(width<1||height<1||width*height>16_777_216)throw new Error(t('请选择不超过 1677 万像素的结果尺寸。','Choose an output size of up to 16.7 million pixels.'));
  defineCRS(crs);defineCRS(source.crs);const result=rasterLayer(name,new Array(width*height).fill(source.nodata),width,height,bounds,crs,source.nodata);result.bands=[];result.style=clone(source.style??{});result.source={...source.source,derived:'resample'};
  for(let band=0;band<source.bands.length;band++){
    const grid=new Array(width*height);
    for(let row=0;row<height;row++){if(row%16===0){check(signal);await tick();}for(let col=0;col<width;col++){const point=gridLocation(result,col,row),[x,y]=crs===source.crs?point:transformPosition(point,crs,source.crs);grid[row*width+col]=gridSample(source,x,y,band,method);}}
    result.bands.push(grid);
  }return result;
}
export async function terrainRaster(source,operation,{azimuth=315,altitude=45,zFactor=1}={},signal) {
  const result=clone(source);result.id=uid();result.name=source.name+' '+operation;result.bands=[new Array(source.width*source.height).fill(source.nodata)];
  const radians=Math.PI/180,az=azimuth*radians,alt=altitude*radians,grid=source.bands[0];
  for(let row=0;row<source.height;row++){
    if(row%16===0){check(signal);await tick();}
    const center=gridLocation(source,Math.floor(source.width/2),row),p=proj4(source.crs,'EPSG:4326',center),px=proj4(source.crs,'EPSG:4326',[center[0]+(source.bounds[2]-source.bounds[0])/source.width,center[1]]),py=proj4(source.crs,'EPSG:4326',[center[0],center[1]+(source.bounds[3]-source.bounds[1])/source.height]);
    const dx=Math.max(.00001,turf.distance(p,px,{units:'meters'})),dy=Math.max(.00001,turf.distance(p,py,{units:'meters'}));
    for(let col=0;col<source.width;col++) {
      const at=(x,y)=>grid[Math.max(0,Math.min(source.height-1,y))*source.width+Math.max(0,Math.min(source.width-1,x))],a=at(col-1,row-1),b=at(col,row-1),c=at(col+1,row-1),d=at(col-1,row),f=at(col+1,row),g=at(col-1,row+1),h=at(col,row+1),i=at(col+1,row+1);
      if([grid[row*source.width+col],a,b,c,d,f,g,h,i].some(v=>v===source.nodata||!Number.isFinite(v)))continue;
      const dzdx=((c+2*f+i)-(a+2*d+g))/(8*dx)*zFactor,dzdy=((a+2*b+c)-(g+2*h+i))/(8*dy)*zFactor,slope=Math.atan(Math.hypot(dzdx,dzdy)),aspect=(Math.atan2(-dzdx,-dzdy)+2*Math.PI)%(2*Math.PI);
      result.bands[0][row*source.width+col]=operation==='slope'?slope/radians:operation==='aspect'?(slope===0?-1:aspect/radians):Math.max(0,255*(Math.sin(alt)*Math.cos(slope)+Math.cos(alt)*Math.sin(slope)*Math.cos(az-aspect)));
    }
  }result.style={palette:operation==='hillshade'?'gray':'terrain',band:0};return result;
}
export function contours(source,interval,base=0) {
  if(!(interval>0))throw new Error('Contour interval must be positive');const stats=rasterStatistics(source),features=[];if(!stats.count)return featureCollection();
  const first=Math.ceil((stats.min-base)/interval)*interval+base;
  for(let level=first;level<=stats.max;level+=interval){
    const lines=[];
    for(let row=0;row<source.height-1;row++)for(let col=0;col<source.width-1;col++) {
      const positions=[[col,row],[col+1,row],[col+1,row+1],[col,row+1]],values=positions.map(([x,y])=>source.bands[0][y*source.width+x]);if(values.some(v=>v===source.nodata||!Number.isFinite(v)))continue;
      const crossings=[];for(let edge=0;edge<4;edge++){const next=(edge+1)%4;if((values[edge]<level)===(values[next]<level))continue;const ratio=(level-values[edge])/(values[next]-values[edge]),a=positions[edge],b=positions[next];crossings.push(gridLocation(source,a[0]+ratio*(b[0]-a[0]),a[1]+ratio*(b[1]-a[1])));}
      if(crossings.length===2)lines.push(crossings);else if(crossings.length===4){const high=(values.reduce((s,v)=>s+v,0)/4)>=level;if(high)lines.push([crossings[0],crossings[3]],[crossings[1],crossings[2]]);else lines.push([crossings[0],crossings[1]],[crossings[2],crossings[3]]);}
    }
    const chains=mergeLineCoordinates(lines,1e-7);if(chains.length)features.push({type:'Feature',properties:{elevation:level},geometry:{type:'MultiLineString',coordinates:chains}});
    if(features.length>10000)throw new Error('Choose a larger contour interval');
  }return featureCollection(features);
}
export function shortestPath(collection,start,end,costField='') {
  const segments=[];for(const feature of collection.features)if(['LineString','MultiLineString'].includes(feature.geometry?.type))turf.segmentEach(feature,segment=>segments.push({...segment,properties:feature.properties}));
  if(!segments.length)throw new Error('Network is empty');const cuts=segments.map(s=>[s.geometry.coordinates[0],s.geometry.coordinates[1]]);
  const snap=p=>{let best;segments.forEach((segment,index)=>{const point=turf.nearestPointOnLine(segment,p,{units:'meters'});if(!best||point.properties.dist<best.distance)best={point:point.geometry.coordinates,index,distance:point.properties.dist};});cuts[best.index].push(best.point);return best.point;};start=snap(start);end=snap(end);
  for(let i=0;i<segments.length;i++)for(let j=i+1;j<segments.length;j++){const intersections=turf.lineIntersect(segments[i],segments[j]);for(const p of intersections.features){cuts[i].push(p.geometry.coordinates);cuts[j].push(p.geometry.coordinates);}}
  const nodes=new Map(),key=p=>p.slice(0,2).map(v=>v.toFixed(8)).join(','),ensure=p=>{const k=key(p);if(!nodes.has(k))nodes.set(k,{point:p,edges:[]});return k;};
  for(let i=0;i<segments.length;i++){
    const origin=segments[i].geometry.coordinates[0],ordered=[...new Map(cuts[i].map(p=>[key(p),p])).values()].sort((a,b)=>turf.distance(origin,a)-turf.distance(origin,b));
    for(let j=0;j<ordered.length-1;j++){const a=ensure(ordered[j]),b=ensure(ordered[j+1]),distance=turf.distance(ordered[j],ordered[j+1],{units:'meters'}),factor=costField?finite(segments[i].properties[costField],1):1,cost=distance*factor;if(factor<0)throw new Error('Route cost factors must not be negative');nodes.get(a).edges.push({to:b,cost,distance});nodes.get(b).edges.push({to:a,cost,distance});}
  }
  const nearest=p=>[...nodes.entries()].reduce((best,[id,node])=>{const distance=turf.distance(p,node.point);return !best||distance<best.distance?{id,distance}:best;},null)?.id;
  const source=nearest(start),target=nearest(end);if(!source||!target)throw new Error('Network is empty');
  const distances=new Map([[source,0]]),parents=new Map(),queue=[{id:source,cost:0}],visited=new Set();
  while(queue.length){queue.sort((a,b)=>b.cost-a.cost);const current=queue.pop();if(visited.has(current.id))continue;visited.add(current.id);if(current.id===target)break;for(const edge of nodes.get(current.id).edges){const next=current.cost+edge.cost;if(next<(distances.get(edge.to)??Infinity)){distances.set(edge.to,next);parents.set(edge.to,current.id);queue.push({id:edge.to,cost:next});}}}
  if(!distances.has(target))throw new Error(t('这两个位置之间没有连通路线。','No connected route exists between these locations.'));
  const ids=[target];while(ids.at(-1)!==source)ids.push(parents.get(ids.at(-1)));ids.reverse();
  if(ids.length===1)ids.push(ids[0]);return turf.lineString(ids.map(id=>nodes.get(id).point),{cost:distances.get(target),lengthMeters:ids.slice(1).reduce((s,id,i)=>s+turf.distance(nodes.get(ids[i]).point,nodes.get(id).point,{units:'meters'}),0)});
}

export function registerAnalysis(e) {
  const add=(id,title,fields,handler,group=t('空间分析','Spatial analysis'),access='edit')=>e.register({id,title,fields,group,access},handler);
  const targetField=()=>layerField('target',t('参照图层','Reference layer'));
  add('vector.buffer',t('缓冲区','Buffer'),[layerField(),field('meters',t('距离（米）','Distance (m)'),'number',{default:100}),field('steps',t('圆弧精度','Arc precision'),'number',{default:16,min:4})],a=>{const layer=getLayer(e,a.layer,'vector'),result=turf.buffer(selectedGeographic(e,layer),a.meters,{units:'meters',steps:Math.max(4,Math.trunc(a.steps))});return analysisLayer(e,layer.name+' buffer',result);});
  for(const operation of ['intersection','union','difference','clip'])add('vector.'+operation,{intersection:t('相交','Intersection'),union:t('合并面','Union'),difference:t('差集／挖洞','Difference / hole'),clip:t('裁剪','Clip')}[operation],[layerField(),targetField()],a=>{
    const layer=getLayer(e,a.layer,'vector'),other=getLayer(e,a.target,'vector'),source=selectedGeographic(e,layer),mask=joinedPolygon(selectedGeographic(e,other));
    if(operation==='clip')return analysisLayer(e,layer.name+' clip',clipCollection(source,mask));
    const first=joinedPolygon(source),collection=featureCollection([first,mask]),result=operation==='intersection'?turf.intersect(collection):operation==='union'?turf.union(collection):turf.difference(collection);
    return analysisLayer(e,layer.name+' '+operation,result?featureCollection([result]):featureCollection());
  });
  add('vector.dissolve',t('按字段融合','Dissolve by field'),[layerField(),field('field',t('分组字段（可留空）','Group field (optional)'))],a=>{const layer=getLayer(e,a.layer,'vector');return analysisLayer(e,layer.name+' dissolve',turf.dissolve(polygons(inGeographic(layer)),a.field?{propertyName:a.field}:{}));});
  add('vector.simplify',t('简化几何','Simplify geometry'),[layerField(),field('tolerance',t('容差（度）','Tolerance (degrees)'),'number',{default:.0001,min:0}),field('quality',t('高精度','High quality'),'checkbox',{default:true})],a=>{const layer=getLayer(e,a.layer,'vector');return analysisLayer(e,layer.name+' simplified',turf.simplify(selectedGeographic(e,layer),{tolerance:Math.max(0,a.tolerance),highQuality:a.quality}));});
  add('vector.hull',t('凸包','Convex hull'),[layerField()],a=>{const layer=getLayer(e,a.layer,'vector'),hull=turf.convex(selectedGeographic(e,layer));if(!hull)throw new Error('At least three non-collinear positions are required');return analysisLayer(e,layer.name+' hull',hull);});
  add('vector.validate',t('检查拓扑／自交','Validate topology / intersections'),[layerField()],a=>{const layer=getLayer(e,a.layer,'vector');return inGeographic(layer).features.map(f=>{if(!f.geometry)return {id:f.id,valid:true,empty:true,selfIntersections:0};let valid=true,message='';try{validateGeometry(f.geometry);valid=turf.booleanValid(f);}catch(error){valid=false;message=error.message;}return {id:f.id,valid,selfIntersections:['Polygon','MultiPolygon','LineString','MultiLineString'].includes(f.geometry.type)?turf.kinks(f).features.length:0,message};});},t('查询','Query'),'read');
  add('vector.repair',t('修复面与清理节点','Repair polygons & clean vertices'),[layerField(),field('method',t('方法','Method'),'select',{options:['bufferZero','unkink','clean'],default:'bufferZero'})],a=>{const layer=getLayer(e,a.layer,'vector'),features=[];for(const f of selectedGeographic(e,layer).features){if(a.method==='clean'){features.push(turf.cleanCoords(f));continue;}if(['Polygon','MultiPolygon'].includes(f.geometry.type)&&a.method!=='unkink'){const reader=new jsts.GeoJSONReader(),writer=new jsts.GeoJSONWriter(),geometry=writer.write(jsts.BufferOp.bufferOp(reader.read(f.geometry),0));if(geometry?.coordinates?.length)features.push({...clone(f),geometry});}else turf.flattenEach(f,g=>features.push(...(g.geometry?.type==='Polygon'?turf.unkinkPolygon(g).features:[g])));}return analysisLayer(e,layer.name+' repaired',featureCollection(features));});
  add('vector.split',t('按交点切割线','Split lines at intersections'),[layerField(),targetField()],a=>{const layer=getLayer(e,a.layer,'vector'),other=getLayer(e,a.target,'vector'),features=[];for(const original of selectedGeographic(e,layer).features)turf.flattenEach(original,line=>{if(line.geometry?.type!=='LineString')return;const points=[];for(const cut of inGeographic(other).features){if(!cut.geometry)continue;if(cut.geometry.type==='Point')points.push(cut);else if(cut.geometry.type==='MultiPoint')turf.flattenEach(cut,p=>points.push(p));else points.push(...turf.lineIntersect(line,cut).features);}const result=points.length?turf.lineSplit(line,turf.multiPoint(points.map(p=>p.geometry.coordinates))):featureCollection([line]);for(const f of result.features){f.properties=clone(line.properties);features.push(f);}});return analysisLayer(e,layer.name+' split',featureCollection(features));});
  add('vector.mergeLines',t('连接线段','Merge connected lines'),[layerField()],a=>{const layer=getLayer(e,a.layer,'vector'),lines=[];for(const f of selectedGeographic(e,layer).features)turf.flattenEach(f,g=>{if(g.geometry.type==='LineString')lines.push(g.geometry.coordinates);});return analysisLayer(e,layer.name+' merged',{type:'Feature',properties:{},geometry:{type:'MultiLineString',coordinates:mergeLineCoordinates(lines)}});});
  add('vector.spatialJoin',t('空间连接与汇总','Spatial join & aggregate'),[layerField(),targetField(),field('predicate',t('关系','Relation'),'select',{options:['intersects','within','nearest'],default:'intersects'}),field('field',t('汇总字段','Aggregate field'))],a=>{const layer=getLayer(e,a.layer,'vector'),other=getLayer(e,a.target,'vector'),targets=inGeographic(other).features;const result=inGeographic(layer).features.map(f=>{let matches=targets.filter(g=>a.predicate==='within'?turf.booleanWithin(g,f):turf.booleanIntersects(g,f));if(a.predicate==='nearest'&&targets.length)matches=[targets.reduce((best,g)=>turf.distance(turf.centroid(f),turf.centroid(g))<turf.distance(turf.centroid(f),turf.centroid(best))?g:best)];const values=matches.map(g=>Number(g.properties[a.field])).filter(Number.isFinite);return {...f,properties:{...f.properties,join_count:matches.length,join_sum:values.reduce((s,v)=>s+v,0),join_mean:values.length?values.reduce((s,v)=>s+v,0)/values.length:null,nearest_id:matches[0]?.id??null}};});return analysisLayer(e,layer.name+' joined',featureCollection(result));});
  add('query.spatial',t('按空间关系选择','Select by location'),[layerField(),targetField(),field('predicate',t('关系','Relation'),'select',{options:['intersects','within','contains','disjoint'],default:'intersects'})],a=>{const layer=getLayer(e,a.layer,'vector'),targets=inGeographic(getLayer(e,a.target,'vector')).features.filter(f=>f.geometry),matches=inGeographic(layer).features.filter(f=>f.geometry&&(a.predicate==='disjoint'?targets.every(g=>turf.booleanDisjoint(f,g)):targets.some(g=>({intersects:()=>turf.booleanIntersects(f,g),within:()=>turf.booleanWithin(f,g),contains:()=>turf.booleanContains(f,g)})[a.predicate]())));return matches.map(f=>({id:f.id,...f.properties}));},t('查询','Query'),'read');
  const spatialFilterFields=()=>[layerField(),targetField(),
    field('predicate',t('空间关系','Spatial relation'),'select',{options:['intersects','within','contains','disjoint'],default:'intersects'}),
    field('features',t('限定要素编号（可留空）','Restrict to feature IDs (optional)'),'json'),
    field('selectedOnly',t('仅限当前选区','Current selection only'),'checkbox',{default:false}),
    field('field',t('属性字段（可留空）','Attribute field (optional)'),'text'),
    field('operator',t('属性关系','Attribute operator'),'select',{options:['equals','contains','greater','less','notEqual','isNull'],default:'equals'}),
    field('value',t('属性值','Attribute value'),'text')];
  const matchSpatialFilter=a=>{
    const layer=getLayer(e,a.layer,'vector'),other=getLayer(e,a.target,'vector');
    if(layer.id===other.id)throw new Error(t('请选择另一个图层作为空间参照。','Choose a different layer as the spatial reference.'));
    const predicate=String(a.predicate??'intersects');
    if(!['intersects','within','contains','disjoint'].includes(predicate))throw new Error(t('不支持的空间关系。','Unsupported spatial relation.'));
    const targets=inGeographic(other).features.filter(f=>f.geometry);
    if(!targets.length)throw new Error(t('参照图层没有可用于筛选的几何要素。','The reference layer has no geometry to filter against.'));
    const explicit=Array.isArray(a.features)&&a.features.length>0;
    const ids=explicit?new Set(a.features.map(String)):a.selectedOnly===true?new Set((e.selection?.layer===layer.id?e.selection.features:[]).map(String)):null;
    if(explicit){const available=new Set(layer.data.features.map(f=>String(f.id)));for(const id of ids)if(!available.has(id))throw new Error(t('部分要素编号不在源图层中。','Some feature IDs are missing from the source layer.'));}
    let attributeTest=null;
    if(a.field!==undefined&&String(a.field).trim()!==''){
      const name=propertyName(a.field),operator=String(a.operator??'equals');
      if(!['equals','contains','greater','less','notEqual','isNull'].includes(operator))throw new Error(t('不支持的查询关系。','Unsupported query operator.'));
      const fields=inferFields(layer.data.features,layer.fields);
      if(!fields.some(f=>f.name===name)&&!layer.data.features.some(f=>Object.hasOwn(f.properties,name)))throw new Error(t('源图层里没有这个字段。','The source layer has no such field.'));
      if(operator!=='isNull'&&(a.value===undefined||a.value===null))throw new Error(t('请提供一个查询值。','Provide a value for this operator.'));
      const number=operator==='greater'||operator==='less'?Number(a.value):null;
      if(number!==null&&(a.value===''||!Number.isFinite(number)))throw new Error(t('这个关系需要数字值。','This operator requires a numeric value.'));
      const text=String(a.value??'');
      const compare={equals:v=>v!=null&&String(v)===text,contains:v=>v!=null&&String(v).includes(text),greater:v=>v!=null&&Number.isFinite(Number(v))&&Number(v)>number,less:v=>v!=null&&Number.isFinite(Number(v))&&Number(v)<number,notEqual:v=>String(v??'')!==text,isNull:v=>v==null}[operator];
      attributeTest=f=>compare(f.properties[name]);
    }
    const matches=inGeographic(layer).features.filter(f=>f.geometry&&(!ids||ids.has(String(f.id)))&&(!attributeTest||attributeTest(f))&&(
      predicate==='disjoint'?targets.every(g=>turf.booleanDisjoint(f,g)):targets.some(g=>({intersects:()=>turf.booleanIntersects(f,g),within:()=>turf.booleanWithin(f,g),contains:()=>turf.booleanContains(f,g)})[predicate]())
    ));
    const byID=new Map(layer.data.features.map(f=>[String(f.id),f]));
    return {layer,matches:matches.map(f=>byID.get(String(f.id))).filter(Boolean)};
  };
  add('query.spatialFilter',t('空间与属性筛选预览','Spatial & attribute filter preview'),spatialFilterFields(),a=>{
    const {matches}=matchSpatialFilter(a);
    return {count:matches.length,featureIDs:matches.map(f=>f.id),rows:matches.slice(0,200).map(f=>({id:f.id,...f.properties})),truncated:matches.length>200};
  },t('查询','Query'),'read');
  add('vector.spatialFilter',t('生成空间筛选图层','Create spatial filter layer'),[...spatialFilterFields(),field('name',t('结果图层名称','Output layer name'),'text')],a=>{
    const {layer,matches}=matchSpatialFilter(a);
    if(!matches.length)throw new Error(t('没有符合筛选条件的要素。','No features match this filter.'));
    const result=analysisLayer(e,a.name?String(a.name):layer.name+' '+t('筛选','filtered'),featureCollection(matches.map(f=>clone(f))),layer.crs);
    const created=e.state.layers.find(l=>l.id===result.layerID);if(created)created.fields=clone(layer.fields);
    return {...result,sourceLayerID:layer.id};
  });
  add('query.nearest',t('最近要素／距离','Nearest features / distances'),[layerField(),targetField()],a=>{const source=inGeographic(getLayer(e,a.layer,'vector')),target=inGeographic(getLayer(e,a.target,'vector')).features.filter(f=>f.geometry);if(!target.length)throw new Error('Reference layer is empty');return source.features.map(f=>{if(!f.geometry)return {id:f.id,nearest:null,meters:null};let nearest,distance=Infinity;for(const g of target){const meters=geometryDistanceMeters(f,g);if(meters<distance){nearest=g;distance=meters;}}return {id:f.id,nearest:nearest?.id??null,meters:distance};});},t('查询','Query'),'read');
  add('network.route',t('最短路径／成本路径','Shortest / least-cost route'),[layerField(),field('startX',t('起点经度','Start longitude'),'number',{default:151.15}),field('startY',t('起点纬度','Start latitude'),'number',{default:-33.885}),field('endX',t('终点经度','End longitude'),'number',{default:151.18}),field('endY',t('终点纬度','End latitude'),'number',{default:-33.87}),field('cost',t('成本倍率字段','Cost-factor field'))],a=>{const layer=getLayer(e,a.layer,'vector'),route=shortestPath(inGeographic(layer),[a.startX,a.startY],[a.endX,a.endY],a.cost);return analysisLayer(e,t('路线','Route'),route);});
  const rasterFields=[layerField()];
  add('raster.statistics',t('栅格统计','Raster statistics'),rasterFields,a=>{const layer=getLayer(e,a.layer,'raster');return layer.bands.map((_,i)=>({band:i+1,...rasterStatistics(layer,i)}));},t('栅格与地形','Raster & terrain'),'read');
  add('raster.georeference',t('设置栅格配准','Set raster georeference'),[layerField(),field('bounds',t('西、南、东、北','West, south, east, north'),'text',{default:'151.145,-33.905,151.215,-33.865'}),field('crs',t('坐标系','CRS'),'text',{default:'EPSG:4326'})],a=>{const layer=editable(getLayer(e,a.layer,'raster')),bounds=String(a.bounds).split(/[,\s]+/).map(Number);if(bounds.length!==4||!bounds.every(Number.isFinite)||bounds[0]>=bounds[2]||bounds[1]>=bounds[3])throw new Error('Invalid bounds');layer.bounds=bounds;layer.crs=defineCRS(a.crs);},t('栅格与地形','Raster & terrain'));
  add('raster.calculate',t('波段计算／指数','Band calculator / index'),[layerField(),field('expression',t('表达式（B1、B2…）','Expression (B1, B2…)'),'text',{default:'(B2-B1)/(B2+B1)'}),field('name',t('结果名称','Result name'))],async(a,signal)=>{const source=getLayer(e,a.layer,'raster'),calculate=compileRasterExpression(a.expression.trim()),result=clone(source);result.id=uid();result.name=a.name||source.name+' calculation';const grid=new Array(source.width*source.height);for(let i=0;i<grid.length;i++){if(i%8192===0){check(signal);await tick();}const values=source.bands.map(b=>b[i]);if(values.some(v=>v===source.nodata||!Number.isFinite(v)))grid[i]=source.nodata;else {const value=calculate(values);grid[i]=Number.isFinite(value)?value:source.nodata;}}result.bands=[grid];publishRaster(e,result);return {layerID:result.id,...rasterStatistics(result)};},t('栅格与地形','Raster & terrain'));
  add('raster.classify',t('阈值／分级分类','Threshold / classify raster'),[layerField(),field('method',t('方法','Method'),'select',{options:['equal','quantile','threshold'],default:'equal'}),field('classes',t('级数','Classes'),'number',{default:5,min:2,max:64}),field('threshold',t('阈值','Threshold'),'number',{default:100})],a=>{const source=getLayer(e,a.layer,'raster'),stats=rasterStatistics(source),count=Math.max(2,Math.min(64,Math.trunc(a.classes))),values=source.bands[0].filter(v=>v!==source.nodata&&Number.isFinite(v)).sort((a,b)=>a-b),breaks=a.method==='threshold'?[a.threshold]:Array.from({length:count-1},(_,i)=>a.method==='quantile'?values[Math.floor(values.length*(i+1)/count)]:stats.min+(stats.max-stats.min)*(i+1)/count),result=clone(source);result.id=uid();result.name+=' classes';result.bands=[source.bands[0].map(v=>v===source.nodata||!Number.isFinite(v)?source.nodata:breaks.reduce((c,b)=>c+Number(v>b),1))];result.classes=breaks;result.style={palette:'classes',band:0};publishRaster(e,result);return {layerID:result.id,breaks};},t('栅格与地形','Raster & terrain'));
  add('raster.resample',t('重采样／重投影','Resample / warp raster'),[layerField(),field('width',t('宽度（像素）','Width (pixels)'),'number',{default:256,min:1}),field('height',t('高度（像素）','Height (pixels)'),'number',{default:256,min:1}),field('crs',t('目标坐标系','Target CRS'),'text',{default:'EPSG:3857'}),field('method',t('采样方法','Sampling'),'select',{options:['nearest','bilinear'],default:'bilinear'})],async(a,signal)=>{const source=getLayer(e,a.layer,'raster'),crs=defineCRS(a.crs),edge=[];for(let i=0;i<=16;i++){const s=i/16;edge.push([source.bounds[0]+s*(source.bounds[2]-source.bounds[0]),source.bounds[1]],[source.bounds[0]+s*(source.bounds[2]-source.bounds[0]),source.bounds[3]],[source.bounds[0],source.bounds[1]+s*(source.bounds[3]-source.bounds[1])],[source.bounds[2],source.bounds[1]+s*(source.bounds[3]-source.bounds[1])]);}const transformed=edge.map(p=>proj4(source.crs,crs,p)),bounds=[Math.min(...transformed.map(p=>p[0])),Math.min(...transformed.map(p=>p[1])),Math.max(...transformed.map(p=>p[0])),Math.max(...transformed.map(p=>p[1]))];if(!bounds.every(Number.isFinite))throw new Error('Projection is undefined over this raster extent');const result=await resampleRaster(source,{...a,crs,bounds,name:source.name+' warped'},signal);return publishRaster(e,result);},t('栅格与地形','Raster & terrain'));
  add('raster.clip',t('按面裁切栅格','Clip raster by polygon'),[layerField(),targetField()],async(a,signal)=>{const source=getLayer(e,a.layer,'raster'),mask=joinedPolygon(inGeographic(getLayer(e,a.target,'vector'))),box=turf.bbox(mask),maskBounds=projectedBounds(box,'EPSG:4326',source.crs),bounds=[Math.max(source.bounds[0],maskBounds[0]),Math.max(source.bounds[1],maskBounds[1]),Math.min(source.bounds[2],maskBounds[2]),Math.min(source.bounds[3],maskBounds[3])];if(bounds[0]>=bounds[2]||bounds[1]>=bounds[3])throw new Error('Clip area does not overlap raster');const width=Math.max(1,Math.round(source.width*(bounds[2]-bounds[0])/(source.bounds[2]-source.bounds[0]))),height=Math.max(1,Math.round(source.height*(bounds[3]-bounds[1])/(source.bounds[3]-source.bounds[1]))),result=await resampleRaster(source,{width,height,bounds,method:'nearest',name:source.name+' clipped'},signal);for(let row=0;row<height;row++)for(let col=0;col<width;col++)if(!turf.booleanPointInPolygon(proj4(source.crs,'EPSG:4326',gridLocation(result,col,row)),mask))for(const band of result.bands)band[row*width+col]=source.nodata;return publishRaster(e,result);},t('栅格与地形','Raster & terrain'));
  add('raster.mosaic',t('拼接栅格','Mosaic rasters'),[layerField(),targetField(),field('width',t('宽度（像素）','Width (pixels)'),'number',{default:256,min:1}),field('height',t('高度（像素）','Height (pixels)'),'number',{default:256,min:1})],async(a,signal)=>{const first=getLayer(e,a.layer,'raster'),second=getLayer(e,a.target,'raster'),secondBounds=projectedBounds(second.bounds,second.crs,first.crs),bounds=[Math.min(first.bounds[0],secondBounds[0]),Math.min(first.bounds[1],secondBounds[1]),Math.max(first.bounds[2],secondBounds[2]),Math.max(first.bounds[3],secondBounds[3])],result=await resampleRaster(first,{width:a.width,height:a.height,bounds,name:first.name+' mosaic'},signal);for(let row=0;row<result.height;row++){if(row%16===0){check(signal);await tick();}for(let col=0;col<result.width;col++){const p=proj4(first.crs,second.crs,gridLocation(result,col,row));for(let b=0;b<result.bands.length;b++){const value=gridSample(second,p[0],p[1],Math.min(b,second.bands.length-1),'bilinear');if(value!==second.nodata&&Number.isFinite(value))result.bands[b][row*result.width+col]=value;}}}return publishRaster(e,result);},t('栅格与地形','Raster & terrain'));
  for(const operation of ['slope','aspect','hillshade'])add('terrain.'+operation,{slope:t('坡度','Slope'),aspect:t('坡向','Aspect'),hillshade:t('山体阴影','Hillshade')}[operation],[layerField(),field('azimuth',t('光照方位角','Light azimuth'),'number',{default:315}),field('altitude',t('光照高度角','Light altitude'),'number',{default:45}),field('zFactor',t('高程倍率','Elevation factor'),'number',{default:1})],async(a,signal)=>{const result=await terrainRaster(getLayer(e,a.layer,'raster'),operation,a,signal);return publishRaster(e,result);},t('栅格与地形','Raster & terrain'));
  add('terrain.contours',t('等高线','Contours'),[layerField(),field('interval',t('高程间隔','Elevation interval'),'number',{default:10,min:.001}),field('base',t('基准高程','Base elevation'),'number',{default:0})],a=>{const source=getLayer(e,a.layer,'raster');return analysisLayer(e,source.name+' contours',contours(source,a.interval,a.base),source.crs);},t('栅格与地形','Raster & terrain'));
  add('terrain.profile',t('高程剖面','Elevation profile'),[layerField(),targetField(),field('samples',t('采样数','Samples'),'number',{default:100,min:2,max:10000})],a=>{const raster=getLayer(e,a.layer,'raster'),line=required(inGeographic(getLayer(e,a.target,'vector')).features.find(f=>f.geometry?.type==='LineString'),'Choose a line layer'),length=turf.length(line,{units:'meters'}),n=Math.max(2,Math.min(10000,Math.trunc(a.samples)));return Array.from({length:n},(_,i)=>{const meters=length*i/(n-1),p=turf.along(line,meters,{units:'meters'}).geometry.coordinates,xy=proj4('EPSG:4326',raster.crs,p);const value=gridSample(raster,xy[0],xy[1],0,'bilinear');return {meters,elevation:value===raster.nodata?null:value,longitude:p[0],latitude:p[1]};});},t('栅格与地形','Raster & terrain'),'read');
  add('raster.sample',t('采样至点图层','Sample raster at points'),[layerField(),targetField(),field('field',t('结果字段','Output field'),'text',{default:'raster_value'})],a=>{const raster=getLayer(e,a.layer,'raster'),points=inGeographic(getLayer(e,a.target,'vector'));for(const f of points.features){if(!f.geometry){f.properties[propertyName(a.field)]=null;continue;}const p=proj4('EPSG:4326',raster.crs,turf.centroid(f).geometry.coordinates);f.properties[propertyName(a.field)]=gridSample(raster,p[0],p[1],0,'bilinear');}return analysisLayer(e,t('采样结果','Sampled values'),points);},t('栅格与地形','Raster & terrain'));
  add('raster.idw',t('反距离加权插值','IDW interpolation'),[layerField(),field('field',t('数值字段','Value field'),'text',{default:'value'}),field('width',t('宽度（像素）','Width (pixels)'),'number',{default:64,min:2}),field('height',t('高度（像素）','Height (pixels)'),'number',{default:64,min:2}),field('power',t('距离指数','Distance power'),'number',{default:2,min:.1})],async(a,signal)=>{const points=inGeographic(getLayer(e,a.layer,'vector')).features.filter(f=>f.geometry?.type==='Point'&&Number.isFinite(Number(f.properties[a.field])));if(points.length<2)throw new Error('At least two points with numeric values are required');const bounds=turf.bbox(featureCollection(points));if(bounds[0]===bounds[2]||bounds[1]===bounds[3])throw new Error('Points must span a two-dimensional area');const width=Math.trunc(a.width),height=Math.trunc(a.height);if(width<2||height<2||width*height>4_194_304)throw new Error('Choose a smaller interpolation grid');const result=rasterLayer(t('插值结果','Interpolated surface'),new Array(width*height).fill(0),width,height,bounds);for(let row=0;row<height;row++){if(row%8===0){check(signal);await tick();}for(let col=0;col<width;col++){const p=gridLocation(result,col,row);let sum=0,weight=0,exact=null;for(const point of points){const d=turf.distance(p,point),value=Number(point.properties[a.field]);if(d<1e-12){exact=value;break;}const w=1/d**Math.max(.1,a.power);sum+=w*value;weight+=w;}result.bands[0][row*width+col]=exact??sum/weight;}}return publishRaster(e,result);},t('栅格与地形','Raster & terrain'));
  add('raster.zonal',t('分区统计','Zonal statistics'),[layerField(),targetField(),field('field',t('分区名称字段','Zone name field'),'text',{default:'name'})],async(a,signal)=>{const raster=getLayer(e,a.layer,'raster'),zones=polygons(inGeographic(getLayer(e,a.target,'vector'))).features,output=[];for(const zone of zones){let sum=0,count=0,min=Infinity,max=-Infinity;for(let row=0;row<raster.height;row++){if(row%16===0){check(signal);await tick();}for(let col=0;col<raster.width;col++){const v=raster.bands[0][row*raster.width+col];if(v===raster.nodata||!Number.isFinite(v))continue;const p=proj4(raster.crs,'EPSG:4326',gridLocation(raster,col,row));if(turf.booleanPointInPolygon(p,zone)){sum+=v;count++;min=Math.min(min,v);max=Math.max(max,v);}}}output.push({zone:zone.properties[a.field]??zone.id,count,sum,min:count?min:null,max:count?max:null,mean:count?sum/count:null});}const features=zones.map((zone,i)=>({...clone(zone),properties:{...zone.properties,zone_count:output[i].count,zone_sum:output[i].sum,zone_min:output[i].min,zone_max:output[i].max,zone_mean:output[i].mean}}));return {...analysisLayer(e,raster.name+' '+t('分区统计','zonal statistics'),featureCollection(features)),statistics:output};},t('栅格与地形','Raster & terrain'));
}
