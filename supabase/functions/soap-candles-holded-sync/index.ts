import { createClient } from "https://esm.sh/@supabase/supabase-js@2.80.0";
const ALLOWED_ORIGIN="https://soap-candles-os.onrender.com";
const cors=(origin:string|null)=>({"access-control-allow-origin":origin===ALLOWED_ORIGIN?ALLOWED_ORIGIN:ALLOWED_ORIGIN,"access-control-allow-methods":"POST, OPTIONS","access-control-allow-headers":"authorization, apikey, content-type, x-client-info, x-supabase-api-version, x-region","vary":"Origin"});
const reply=(body:unknown,status=200,origin:string|null=null)=>new Response(JSON.stringify(body),{status,headers:{...cors(origin),"content-type":"application/json","cache-control":"no-store"}});
const safeMoney=(x:unknown):number|null=>{
 if(x===null||x===undefined||x==="")return null;
 if(typeof x==="number")return Number.isFinite(x)?Math.round(x*100)/100:null;
 if(typeof x==="object"&&!Array.isArray(x)){
  const v=x as Record<string,unknown>;
  for(const field of ["value","amount","total","numeric","number"]){
   if(v[field]!==undefined){const n=safeMoney(v[field]);if(n!==null)return n;}
  }
  return null;
 }
 if(typeof x!=="string")return null;
 const s=x.trim().replace(/\s|\u00a0|€|EUR/gi,"");
 if(!/^-?[0-9.,]+$/.test(s))return null;
 const lastDot=s.lastIndexOf("."),lastComma=s.lastIndexOf(",");
 let decimal:string;
 if(lastDot>=0&&lastComma>=0)decimal=lastDot>lastComma?".":",";
 else if(lastComma>=0)decimal=",";
 else decimal=".";
 const cleaned=decimal===","?s.replace(/\./g,"").replace(",","."):s.replace(/,/g,"");
 const n=Number(cleaned);
 return Number.isFinite(n)?Math.round(n*100)/100:null;
};
const safeDate=(x:unknown)=>{if(typeof x!=="string")return null;const d=x.slice(0,10);return /^\d{4}-\d{2}-\d{2}$/.test(d)?d:null;};
Deno.serve(async(req:Request)=>{
 const origin=req.headers.get("origin");
 if(req.method==="OPTIONS")return new Response(null,{status:204,headers:cors(origin)});
 if(req.method!=="POST")return reply({error:"Método no permitido"},405,origin);
 if(origin&&origin!==ALLOWED_ORIGIN)return reply({error:"Origen no permitido"},403,origin);
 try{
 const sb=Deno.env.get("SUPABASE_URL"),service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
 if(!sb||!service)return reply({error:"Configuración de Supabase incompleta"},503,origin);
 const admin=createClient(sb,service,{auth:{autoRefreshToken:false,persistSession:false}});
 const body=await req.json().catch(()=>({}));
 const cronToken=Deno.env.get("HOLDED_SYNC_CRON_TOKEN");
 const supplied=req.headers.get("x-holded-sync-token")||"";
 let isCron=false;
 if(cronToken&&cronToken.length>=24&&supplied.length===cronToken.length){
   const a=new TextEncoder().encode(cronToken),b=new TextEncoder().encode(supplied);
   let diff=0;for(let i=0;i<a.length;i++)diff|=a[i]^b[i];
   isCron=diff===0;
 }
 if(isCron&&!["sync","ledger-probe","ledger-sync"].includes(body?.action))return reply({error:"La credencial programada solo permite sincronizar"},403,origin);
 if(!isCron){
   const jwt=(req.headers.get("authorization")||"").replace(/^Bearer\s+/i,"");
   if(!jwt)return reply({error:"Inicia sesión en el OS"},401,origin);
   const user=await admin.auth.getUser(jwt);
   if(user.error||!user.data.user)return reply({error:"Sesión inválida"},401,origin);
   const profile=await admin.from("profiles").select("role,active").eq("id",user.data.user.id).maybeSingle();
   if(profile.error||profile.data?.role!=="admin"||profile.data?.active!==true)return reply({error:"Solo administración"},403,origin);
 }
 const key=Deno.env.get("HOLDED_API_KEY");
 if(!key)return reply({error:"No se ha configurado HOLDED_API_KEY en los secretos de Supabase"},503,origin);
 if(body?.action==="classify"){
 const id=String(body.id||""),scope=String(body.scope||""),category=String(body.category||"");
 const categories=["local","materials","staff","marketing","platforms","fees","private_events","equipment","other"];
 const allocation=Number(body.allocation_percent??100);
 if(!id||id.length>160||!["soap","other","shared","unreviewed"].includes(scope))return reply({error:"Clasificación no válida"},400,origin);
 if((scope==="soap"||scope==="shared")&&!categories.includes(category))return reply({error:"Selecciona una categoría"},400,origin);
 if(!Number.isFinite(allocation)||allocation<0||allocation>100||(scope==="shared"&&(allocation<=0||allocation>=100)))return reply({error:"Porcentaje de imputación no válido"},400,origin);
 const next={scope_status:scope,expense_category:scope==="soap"||scope==="shared"?category:null,allocation_percent:scope==="shared"?allocation:100,reviewed_at:new Date().toISOString()};
 const changed=await admin.from("os_holded_purchase_candidates").update(next).eq("id",id).select("id").maybeSingle();
 if(changed.error)throw changed.error;
 if(!changed.data)return reply({error:"Documento no encontrado"},404,origin);
 return reply({ok:true,message:"Clasificación guardada. No se ha creado aún el gasto contable."},200,origin);
 }
 if(body?.action==="inspect_details"){
  const q=await admin.from("os_holded_purchase_candidates").select("id,supplier,description,line_summary,scope_status,suggested_category").eq("scope_status","soap").is("suggested_category",null).neq("detail_status","priced_lines_verified").limit(25);
  if(q.error)throw q.error;
  const docs=q.data||[];let withItems=0,withoutItems=0,failed=0;const results:any[]=[];
  for(let at=0;at<docs.length;at+=3){
    const batch=await Promise.all(docs.slice(at,at+3).map(async(d:any)=>{
      try{
        const res=await fetch("https://api.holded.com/api/v2/purchases/"+encodeURIComponent(d.id),{headers:{Authorization:"Bearer "+key,Accept:"application/json"},signal:AbortSignal.timeout(12000)});
        if(!res.ok)return {id:d.id,status:"http_"+res.status,items:[]};
        const payload=await res.json();
        const objects=[payload,payload?.data,payload?.purchase,payload?.result,payload?.document].filter(x=>x&&typeof x==="object"&&!Array.isArray(x));
        const arrays=objects.flatMap((o:any)=>[o.lines,o.items,o.products,o.details,o.concepts].filter(Array.isArray));
        const items=arrays.flatMap((arr:any[])=>arr.map((v:any)=>typeof v==="string"?v:String(v?.name||v?.description||v?.concept||v?.title||v?.product?.name||"").trim())).filter((v:string)=>v.length>2&&v.length<400);
        const distinct=[...new Set(items)].slice(0,40);
        const useful=distinct.filter((v:string)=>!["www.amazon","amznbusiness"].includes(v.toLowerCase())&&!v.toLowerCase().includes("mercadona cc principe pio")&&v.toLowerCase()!==String(d.supplier||"").toLowerCase()&&!String(d.description||"").toLowerCase().includes(v.toLowerCase())&&!String(d.line_summary||"").toLowerCase().includes(v.toLowerCase()));
        const status=useful.length?"items_found":"no_product_detail";
        const update=await admin.from("os_holded_purchase_candidates").update({detail_status:status,detail_checked_at:new Date().toISOString(),detail_items:useful}).eq("id",d.id);
        if(update.error)throw update.error;
        return {id:d.id,status,items:useful};
      }catch(e){return {id:d.id,status:"error",items:[],error:String(e).slice(0,100)}}
    }));
    for(const item of batch){results.push(item);if(item.status==="items_found")withItems++;else if(item.status==="no_product_detail")withoutItems++;else failed++;}
  }
  return reply({ok:true,checked:docs.length,with_product_detail:withItems,without_product_detail:withoutItems,failed,results},200,origin);
 }
 if(body?.action==="hydrate"){
   const q=await admin.from("os_holded_purchase_candidates").select("id,total").contains("tags",["soapandcandles"]).is("total",null).order("document_date",{ascending:false}).limit(50);
   if(q.error)throw q.error;const docs=q.data||[];
   let updated=0,failed=0,nonNumeric=0;const diagnostics:any[]=[];
   for(let start=0;start<docs.length;start+=3){
      const results=await Promise.all(docs.slice(start,start+3).map(async(x:any)=>{
        try{
          const rs=await fetch("https://api.holded.com/api/v2/purchases/"+encodeURIComponent(x.id),{headers:{Authorization:"Bearer "+key,Accept:"application/json"},signal:AbortSignal.timeout(10000)});
          if(!rs.ok)return {id:x.id,error:"HTTP "+rs.status};
          const payload=await rs.json();
          const options=[payload,payload?.data,payload?.purchase,payload?.result,payload?.document,payload?.items?.[0]].filter(y=>y&&typeof y==="object"&&!Array.isArray(y));
          const v=options.find(y=>safeMoney(y.total)!==null)||options.find(y=>safeMoney(y.amounts?.total)!==null);
          const total=safeMoney(v?.total??v?.amounts?.total),subtotal=safeMoney(v?.subtotal??v?.amounts?.subtotal),tax=safeMoney(v?.tax??v?.amounts?.tax);
          if(total===null)return {id:x.id,error:"missing_amount",shape:Object.keys(payload||{}).slice(0,16),nested:options.slice(1,3).map(y=>Object.keys(y).slice(0,14)),money_shapes:Object.fromEntries(["subtotal","total","tax"].map(field=>{const m=payload?.[field];return [field,{type:typeof m,empty:m===null,keys:m&&typeof m==="object"?Object.keys(m).slice(0,12):[],sample:typeof m==="string"?m.slice(0,42):null}]}))};
          return {id:x.id,total,subtotal,tax};
        }catch(e){return {id:x.id,error:String(e).slice(0,70)}}
      }));
      for(const x of results){
        if("total" in x && typeof x.total==="number"){const u=await admin.from("os_holded_purchase_candidates").update({total:x.total,subtotal:x.subtotal,tax:x.tax,imported_at:new Date().toISOString()}).eq("id",x.id);if(u.error)throw u.error;updated++;}
        else if(x.error==="missing_amount"){nonNumeric++;if(diagnostics.length<2)diagnostics.push({top_level_keys:x.shape,nested_keys:x.nested,money_shapes:x.money_shapes});}
        else failed++;
      }
   }
   return reply({ok:true,checked:docs.length,updated,missing_amount:nonNumeric,failed,diagnostics,remaining:"Usa este botón de nuevo si quedan importes pendientes."},200,origin);
 }
 if(body?.action==="ledger-sync"){
  const now=new Date(),start=body?.initial===true&&!isCron?"2026-10-01":new Date(Date.UTC(now.getUTCFullYear(),now.getUTCMonth()-1,1)).toISOString().slice(0,10),end=now.toISOString().slice(0,10);
  const rows:any[]=[];let cursor:string|null=null,pages=0;const seen=new Set<string>();
  do{
    const url=new URL("https://api.holded.com/api/v2/ledger-entries");
    url.searchParams.set("start_date",start);url.searchParams.set("end_date",end);url.searchParams.set("limit","100");if(cursor)url.searchParams.set("cursor",cursor);
    const response=await fetch(url,{headers:{Authorization:"Bearer "+key,Accept:"application/json"},signal:AbortSignal.timeout(20000)});
    if(!response.ok)return reply({ok:false,error:"Holded ledger HTTP "+response.status,pages},502,origin);
    const payload=await response.json();
    if(!Array.isArray(payload?.items)||typeof payload?.has_more!=="boolean")return reply({ok:false,error:"Formato inesperado del libro contable"},502,origin);
    rows.push(...payload.items);pages++;
    if(rows.length>15000||pages>150)return reply({ok:false,error:"Límite de paginación; sin escritura",pages},409,origin);
    if(!payload.has_more)break;
    if(typeof payload.cursor!=="string"||!payload.cursor||seen.has(payload.cursor))return reply({ok:false,error:"Cursor inconsistente; sin escritura"},409,origin);
    cursor=payload.cursor;seen.add(cursor);
  }while(true);
  const parseDate=(value:any)=>{const v=String(value||"");const parts=v.split("/");return parts.length===3&&parts[0].length===2&&parts[1].length===2&&parts[2].length===4?parts[2]+"-"+parts[1]+"-"+parts[0]:v.length===10&&v[4]==="-"&&v[7]==="-"?v:null};
  const tagged=rows.filter(x=>Array.isArray(x.tags)&&x.tags.some((t:any)=>String(t).toLowerCase()==="soapandcandles")&&/^[67]/.test(String(x.account||"")));
  const mapped=tagged.map(x=>({id:String(x.id||"")+":"+String(x.line??""),entry_number:String(x.entry_number??""),line_number:String(x.line??""),entry_date:parseDate(x.date),account:String(x.account??""),debit:safeMoney(x.debit),credit:safeMoney(x.credit),tags:x.tags,description:String(x.description||"").slice(0,1000),doc_description:String(x.doc_description||"").slice(0,1000),entry_type:String(x.type||"").slice(0,100),imported_at:new Date().toISOString()}));
  if(mapped.some(x=>!x.entry_date||!x.id||x.id===":"||x.debit===null||x.credit===null))return reply({ok:false,error:"Asientos incompletos; no se ha guardado nada"},409,origin);
  const closed=await admin.from("os_expense_monthly_closures").select("period").eq("status","validated");if(closed.error)throw closed.error;
  const closedPeriods=new Set((closed.data||[]).map((x:any)=>String(x.period).slice(0,7)));
  const eligible=mapped.filter(x=>!closedPeriods.has(x.entry_date.slice(0,7)));
  const unique=[...new Map(eligible.map(x=>[x.id,x])).values()];
  for(let at=0;at<unique.length;at+=200){const up=await admin.from("os_holded_ledger_lines").upsert(unique.slice(at,at+200),{onConflict:"id"});if(up.error)throw up.error;}
  // Apuntes que Holded ya no devuelve en el mismo rango (corregidos o borrados): se quitan, con tope de seguridad.
  const fetchedIds=new Set(mapped.map(x=>x.id));
  const existing=await admin.from("os_holded_ledger_lines").select("id,entry_date").gte("entry_date",start).lte("entry_date",end).limit(20000);if(existing.error)throw existing.error;
  const stale=(existing.data||[]).filter((x:any)=>!fetchedIds.has(String(x.id))&&!closedPeriods.has(String(x.entry_date).slice(0,7))).map((x:any)=>String(x.id));
  let removed=0,removalSkipped=false;
  if(stale.length&&mapped.length&&stale.length<=Math.max(10,Math.floor((existing.data||[]).length*0.2))){for(let at=0;at<stale.length;at+=200){const del=await admin.from("os_holded_ledger_lines").delete().in("id",stale.slice(at,at+200));if(del.error)throw del.error;removed+=Math.min(200,stale.length-at);}}else if(stale.length)removalSkipped=true;
  return reply({ok:true,start,end,pages,fetched:rows.length,tagged_pnl_lines:tagged.length,upserted:unique.length,closed_skipped:mapped.length-eligible.length,stale_removed:removed,stale_removal_skipped:removalSkipped,stale_found:stale.length},200,origin);
 }
 if(body?.action==="ledger-probe"){
  const url=new URL("https://api.holded.com/api/v2/ledger-entries");url.searchParams.set("start_date","2026-10-01");url.searchParams.set("end_date","2026-10-03");url.searchParams.set("limit","5");
  const response=await fetch(url,{headers:{Authorization:"Bearer "+key,Accept:"application/json"},signal:AbortSignal.timeout(15000)});
  const raw=await response.text();
  if(!response.ok)return reply({ok:false,status:response.status,error:raw.slice(0,350)},502,origin);
  let data:any;try{data=JSON.parse(raw)}catch{return reply({ok:false,error:"non-json",preview:raw.slice(0,150)},502,origin)}
  const first=Array.isArray(data?.items)?data.items[0]:null;
  return reply({ok:true,status:response.status,top_keys:Object.keys(data||{}),count:data?.items?.length,has_more:data?.has_more,first_item:first},200,origin);
 }
 if(body?.action!=="sync")return reply({error:"Acción no permitida"},400,origin);
 const items:any[]=[];let cursor:string|null=null;let pages=0;let more=false;const seen=new Set<string>();
 do{
   const url=new URL("https://api.holded.com/api/v2/purchases");
   url.searchParams.set("start_date","2026-01-01");
   url.searchParams.set("limit","100");
   if(cursor)url.searchParams.set("cursor",cursor);
   const response=await fetch(url,{method:"GET",headers:{Authorization:"Bearer "+key,Accept:"application/json"},signal:AbortSignal.timeout(16000)});
   if(!response.ok){const code=response.status;return reply({error:code===401?"Holded: token no válido":code===403?"Holded: permiso de compras insuficiente":code===429?"Holded: límite de llamadas alcanzado":"Holded: error HTTP "+code,status_code:code},502,origin);}
   const data=await response.json();
   if(!Array.isArray(data.items))return reply({error:"La respuesta de Holded no tiene el formato esperado"},502,origin);
   items.push(...data.items);pages++;
   more=Boolean(data.has_more);
   const next=typeof data.cursor==="string"?data.cursor:null;
   if(more&&(!next||seen.has(next)))return reply({error:"Paginación inconsistente en Holded. Sin importación.",pages},502,origin);
   if(next){seen.add(next);cursor=next;}
   if(items.length>3500)return reply({error:"Demasiados documentos para una única revisión. Sin importación.",pages},413,origin);
 }while(more&&pages<35);
 if(more)return reply({error:"Hay más páginas sin recuperar. Sin importación para evitar un histórico parcial.",pages,fetched:items.length},409,origin);
 const ids=items.map(x=>String(x?.id||"")).filter(Boolean);
 if(ids.length!==items.length)return reply({error:"Holded devolvió documentos sin identificador; no se ha importado nada"},502,origin);
 const previous=new Map<string,any>();
 for(let at=0;at<ids.length;at+=300){const q=await admin.from("os_holded_purchase_candidates").select("id,scope_status,expense_category,allocation_percent,linked_expense_id,reviewed_at,subtotal,tax,total,detail_items,detail_status,detail_checked_at").in("id",ids.slice(at,at+300));if(q.error)throw q.error;for(const x of q.data||[])previous.set(x.id,x);}
 const rulesQuery=await admin.from("os_expense_classification_rules").select("rule_name,match_field,match_pattern,category,subcategory,priority,confidence").eq("enabled",true).order("priority",{ascending:true});
 if(rulesQuery.error)throw rulesQuery.error;
 const classifySuggestion=(supplier:string,description:string)=>{
  const a=(supplier||"").toLowerCase(),b=(description||"").toLowerCase();
  return (rulesQuery.data||[]).find((r:any)=>{const v=r.match_field==="supplier"?a:r.match_field==="description"?b:a+" "+b;return v.includes(String(r.match_pattern).toLowerCase());})||null;
 };
 const extractPricedLines=(x:any,expected:number|null)=>{
  const lines=Array.isArray(x.lines)?x.lines:[];
  if(lines.length===0||lines.length>80||expected===null)return null;
  const parsed=lines.map((line:any)=>{
   const name=String(line?.name||line?.description||line?.concept||"").trim().slice(0,240);
   const base=safeMoney(line?.subtotal??line?.base_amount??line?.amount);
   if(name.length<=2||base===null||base<0)return null;
   const rawQuantity=line?.quantity??line?.units;
   const quantity=typeof rawQuantity==="number"?rawQuantity:
     typeof rawQuantity==="string"&&/^\d+(?:[.,]\d+)?$/.test(rawQuantity.trim())?Number(rawQuantity.replace(",",".")):null;
   const unit=typeof line?.unit==="string"?line.unit.trim().slice(0,32):null;
   return {name,base_amount:base,...(quantity!==null&&Number.isFinite(quantity)&&quantity>0?{quantity}:{}),...(unit?{unit}:{})};
  });
  if(parsed.some((v:any)=>!v))return null;
  const sum=parsed.reduce((a:number,v:any)=>a+v.base_amount,0);
  return Math.abs(sum-expected)<0.02?parsed:null;
 };
 const candidates=items.map(x=>{
  const id=String(x.id),prev=previous.get(id),dt=safeDate(x.date);
  const pricedLines=extractPricedLines(x,safeMoney(x.subtotal)??prev?.subtotal??null);
  return {id,document_number:String(x.document_number||x.number||"").slice(0,140)||null,
   supplier:String(x.contact_name||x.supplier_name||"Proveedor sin identificar").slice(0,220),
   description:String(x.description||"").slice(0,600)||null,
   document_date:dt,due_date:safeDate(x.due_date),
   subtotal:safeMoney(x.subtotal)??prev?.subtotal??null,tax:safeMoney(x.tax)??prev?.tax??null,total:safeMoney(x.total)??prev?.total??null,
   currency:String(x.currency||"EUR").slice(0,6),payment_status:String(x.status||"unknown").slice(0,32),
   payment_total:safeMoney(x.payments_total),payment_pending:safeMoney(x.payments_pending),
   tags:Array.isArray(x.tags)?x.tags.filter((y:unknown)=>typeof y==="string").slice(0,20).map((y:string)=>y.slice(0,80)):[],
   line_summary:Array.isArray(x.lines)?x.lines.slice(0,5).map((l:any)=>String(l.name||l.description||"")).filter(Boolean).join(" · ").slice(0,600):null,
   detail_items:pricedLines??prev?.detail_items??[],detail_status:pricedLines?"priced_lines_verified":prev?.detail_status??"not_checked",detail_checked_at:pricedLines?new Date().toISOString():prev?.detail_checked_at??null,
   scope_status:prev?.scope_status||((Array.isArray(x.tags)&&x.tags.some((t:unknown)=>String(t).trim().toLowerCase()==="soapandcandles"))?"soap":"unreviewed"),expense_category:prev?.reviewed_at?prev.expense_category:(classifySuggestion(String(x.contact_name||x.supplier_name||""),[String(x.description||""),...(Array.isArray(x.lines)?x.lines.map((l:any)=>String(l.name||l.description||"")):[])].join(" "))?.category||prev?.expense_category||"other"),
   allocation_percent:prev?.allocation_percent??100,linked_expense_id:prev?.linked_expense_id||null,
   suggested_category:classifySuggestion(String(x.contact_name||x.supplier_name||""),[String(x.description||""),...(Array.isArray(x.lines)?x.lines.map((l:any)=>String(l.name||l.description||"")):[])].join(" "))?.category||null,suggestion_rule:classifySuggestion(String(x.contact_name||x.supplier_name||""),[String(x.description||""),...(Array.isArray(x.lines)?x.lines.map((l:any)=>String(l.name||l.description||"")):[])].join(" "))?.rule_name||null,suggestion_confidence:classifySuggestion(String(x.contact_name||x.supplier_name||""),[String(x.description||""),...(Array.isArray(x.lines)?x.lines.map((l:any)=>String(l.name||l.description||"")):[])].join(" "))?.confidence||null,reviewed_at:prev?.reviewed_at||null,imported_at:new Date().toISOString()};
 });
 for(let at=0;at<candidates.length;at+=200){const up=await admin.from("os_holded_purchase_candidates").upsert(candidates.slice(at,at+200),{onConflict:"id"});if(up.error)throw up.error;}
 const eligible=candidates.filter(x=>x.scope_status==="soap"&&x.tags.some((t:string)=>t.toLowerCase()==="soapandcandles")&&x.total!==null&&x.subtotal!==null&&x.tax!==null&&Math.abs((x.subtotal||0)+(x.tax||0)-(x.total||0))<0.02&&x.document_date);
 const financials=eligible.map(x=>({source:"holded",external_id:x.id,holded_document_id:x.id,supplier:x.supplier,description:x.line_summary||x.description||"Factura Holded",category:x.expense_category||"other",subcategory:x.expense_category==="materials"?"Compra de stock o consumibles (requiere asignación de consumo)":null,invoice_date:x.document_date,accounting_period:x.document_number?.trim()==="GV0000000004"?"2026-09-01":x.document_date?.slice(0,7)+"-01",base_amount:x.subtotal,vat_amount:x.tax,payment_status:"unknown",document_reference:x.document_number?.trim()||null,verification_status:"needs_review",notes:"Origen Holded, etiqueta soapandcandles. Clasificación sugerida por reglas; revisar si no hay detalle inequívoco. No interpretar pagos como conciliados; no duplicar compra de stock y consumo."}));
 let inserted_candidates=0;
 if(financials.length){
  const existingRes=await admin.from("os_expenses").select("id,external_id,base_amount,vat_amount,total_amount,invoice_date,supplier,description,document_reference,verification_status,classification_reviewed_at").eq("source","holded").in("external_id",financials.map(x=>x.external_id));
  if(existingRes.error)throw existingRes.error;
  const existing=new Map((existingRes.data||[]).map((x:any)=>[x.external_id,x]));
  const newExpenses=financials.filter(x=>!existing.has(x.external_id));
  if(newExpenses.length){const exp=await admin.from("os_expenses").upsert(newExpenses,{onConflict:"source,external_id",ignoreDuplicates:true});if(exp.error)throw exp.error;}
  for(const f of financials){
   const old:any=existing.get(f.external_id);if(!old)continue;
   const changes:any={};
   for(const key of ["base_amount","vat_amount","invoice_date","supplier","description","document_reference"]){
    if(String(old[key]??"")!==String((f as any)[key]??""))changes[key]=(f as any)[key];
   }
   if(Object.keys(changes).length){
    if(old.verification_status==="verified")continue;
    const update=await admin.from("os_expenses").update(changes).eq("id",old.id).neq("verification_status","verified");
    if(update.error)throw update.error;
   }
  }
  inserted_candidates=financials.length;
 }
 const classified=await admin.rpc("os_apply_confident_expense_classifications");
 if(classified.error)throw classified.error;
 const log=await admin.from("os_holded_import_runs").insert({fetched_count:items.length,upserted_count:candidates.length,page_count:pages,status:"synced_tagged_expenses_pending_reconciliation",note:"Importación desde 2026-01-01 por etiqueta soapandcandles; solo documentos elegibles, pendientes de conciliación bancaria."});
 if(log.error)throw log.error;
 return reply({ok:true,fetched:items.length,pages,unreviewed:candidates.filter(x=>x.scope_status==="unreviewed").length,expenses_considered:inserted_candidates,message:"Documentos con tag soapandcandles añadidos al registro de Gastos de forma idempotente. Sin conciliación de banco ni recálculo de Resultados."},200,origin);
 }catch(e){return reply({error:"No se pudo completar la lectura de Holded. Revisa permisos y logs de la función.",detail:String(e).slice(0,220)},500,origin);}
});