#!/bin/sh
# 4G-MTM · OpenWrt
set -eu
[ "$(id -u)" = 0 ] && [ -f /etc/openwrt_release ] || { echo 'Run as root on OpenWrt'; exit 1; }
mode=${1:-standard}
case "$mode" in standard|--full|--ui-only) ;; *) echo 'Usage: sh install.sh [--full|--ui-only]'; exit 2;; esac
if [ "$mode" != --ui-only ]; then
 packages='luci-base luci-mod-network rpcd jsonfilter jshn usb-modeswitch kmod-usb2 kmod-usb-net kmod-usb-net-cdc-ether kmod-usb-net-rndis kmod-usb-net-cdc-ncm'
 if [ "$mode" = --full ]; then
  packages="$packages kmod-usb-net-qmi-wwan kmod-usb-net-cdc-mbim kmod-usb-net-huawei-cdc-ncm kmod-usb-serial-option uqmi umbim comgt-ncm luci-proto-qmi luci-proto-mbim luci-proto-ncm"
 fi
 if command -v apk >/dev/null; then
  apk update && apk add $packages || exit 1
 elif command -v opkg >/dev/null; then
  installed=$(opkg list-installed | awk '{print $1}')
  missing=''
  for pkg in $packages; do
   if ! printf '%s\n' "$installed" | grep -Fxq "$pkg"; then
    missing="$missing $pkg"
   fi
  done
  if [ -n "$missing" ]; then
   opkg update && opkg install $missing || exit 1
  fi
 else echo 'opkg or apk required'; exit 1; fi
fi
for bin in rpcd ubus jsonfilter flock wget ip nc; do command -v "$bin" >/dev/null || { echo "Missing $bin"; exit 1; }; done
[ -d /www/luci-static/resources/view ] || { echo 'Install LuCI first'; exit 1; }
work=$(mktemp -d /tmp/mtm.XXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir -p /usr/lib/omni4g /usr/libexec/rpcd /usr/share/luci/menu.d /usr/share/rpcd/acl.d /etc/hotplug.d/net
cat > "$work/detect" <<'MTM_EOF'
#!/bin/sh
# Only use an on-link private IPv4 gateway on a USB interface.
find_modem() {
 state=$(ifstatus modem4g 2>/dev/null) || return 1
 dev=$(echo "$state" | jsonfilter -e '@.l3_device')
 case "$dev" in ''|*[!0-9a-zA-Z_-]*) return 1;; esac
 usb=/sys/class/net/$dev/device/..
 [ -f "$usb/idVendor" ] || return 1
 vid=$(cat "$usb/idVendor")
 pid=$(cat "$usb/idProduct")
 gw=$(echo "$state" | jsonfilter -e '@.route[@.target="0.0.0.0"].nexthop' | head -1)
 [ -n "$gw" ] || gw=$(echo "$state" | jsonfilter -e '@.data.dhcpserver')
 echo "$gw" | awk -F. 'NF==4 && ($1==10 || ($1==172 && $2>=16 && $2<=31) || ($1==192 && $2==168)){for(i=1;i<=4;i++)if($i!~/^[0-9]+$/||$i>255)exit 1;ok=1} END{exit !ok}' || return 1
 ip -4 route get "$gw" | awk -v d="$dev" '$2=="dev" && $3==d{found=1} END{exit !found}'
}
MTM_EOF
cat > "$work/modem4g" <<'MTM_EOF'
#!/bin/sh
case "$1" in
list) echo '{"status": {}, "probe": {}, "resources": {}, "connect": {}, "disconnect": {}, "automatic": {}, "lte": {}, "umts": {}}'; exit 0 ;;
call) case "$2" in status|resources|probe|connect|disconnect|automatic|lte|umts) ;; *) exit 1 ;; esac ;;
*) exit 1 ;;
esac
fail(){ json_add_boolean online 0; json_dump; exit 0; }
if [ "$2" = resources ]; then
 read -r tag user nice sys idle wait irq soft steal rest </proc/stat
 total=$((user+nice+sys+idle+wait+irq+soft+steal))
 idle=$((idle+wait))
 while read -r key amount unit; do
  case "$key" in MemTotal:) ram=$amount;; MemAvailable:) available=$amount;break;; esac
 done </proc/meminfo
 printf '{"total":"%s","idle":"%s","ram":%s,"available":%s}\n' "$total" "$idle" "$ram" "$available"; exit 0
fi
. /usr/share/libubox/jshn.sh
json_init
umask 077
mkdir -p /var/run/mtm4g
cache=/var/run/mtm4g/status
exec 8>/var/run/mtm4g/lock
flock 8 || fail
read -r uptime rest </proc/uptime
now=${uptime%.*}
if [ "$2" = status ] && [ -s "$cache" ]; then
 read -r stamp < "$cache"
 if [ "$((now-stamp))" -lt 6 ]; then tail -n +2 "$cache"; exit 0; fi
fi
[ "$2" = status ] || [ "$2" = probe ] || rm -f "$cache"
. /usr/lib/omni4g/detect
find_modem || fail
json_add_string gateway "$gw"
json_add_string device "$dev"
json_add_string usb "$vid:$pid"
json_add_string product "$(cat "$usb/product" 2>/dev/null | head -c 80)"
case "$vid" in
 12d1) brand=Huawei;;
 19d2) brand=ZTE;;
 *) brand=$(cat "$usb/manufacturer" 2>/dev/null | head -c 60);;
esac
json_add_string brand "$brand"
route=0; ip -4 route get 1.1.1.1 | grep -q "dev $dev " && route=1
json_add_boolean via4g "$route"
if [ "$2" = probe ]; then
 good=0
 if ping -c1 -W2 -I "$dev" 1.1.1.1 >/dev/null 2>&1; then good=1; fi
 json_add_boolean reachable "$good"; json_dump; exit 0
fi
generic(){
 [ "$2" = status ] || fail
 json_add_boolean online 1
 json_add_string api "$1"
 json_add_string CurrentDownload "$(cat "/sys/class/net/$dev/statistics/rx_bytes")"
 json_add_string CurrentUpload "$(cat "/sys/class/net/$dev/statistics/tx_bytes")"
 json_dump; exit 0
}
if [ "$vid" = 19d2 ] && [ "$2" = status ]; then
 z=$(wget -qO- -T 2 --header="Referer: http://$gw/" "http://$gw/goform/goform_get_cmd_process?isTest=false&multi_data=1&cmd=model_name,network_provider,network_type,signalbar,lte_rsrp,lte_rsrq,lte_snr,ppp_status" 2>/dev/null | head -c 8192)
 for pair in model_name:DeviceName network_provider:FullName network_type:radio signalbar:SignalIcon lte_rsrp:rsrp lte_rsrq:rsrq lte_snr:sinr ppp_status:wanStatus; do
  v=$(echo "$z" | jsonfilter -e "@.${pair%:*}" 2>/dev/null | head -c 80)
  [ -z "$v" ] || json_add_string "${pair#*:}" "$v"
 done
 generic zte "$2"
fi
[ "$vid" = 12d1 ] || generic usb "$2"
if [ -s /var/run/omni4g-proxy ]; then
 read -r target bind </var/run/omni4g-proxy
 [ -n "$bind" ] || bind=$(uci -q get network.modemui.ipaddr)
 if [ "$target" = "$gw" ] && netstat -lnt | awk -v addr="$bind:8088" '$4==addr {ok=1} END{exit !ok}'; then
  json_add_string proxy "$bind"
 fi
fi
base=http://$gw/api
get(){
 # The HiLink API returns small uncompressed XML replies. Limit the response
 # and close the connection after each request. rpcd limits total runtime.
 printf 'GET /api/%s HTTP/1.0\r\nHost: %s\r\nCookie: %s\r\nConnection: close\r\n\r\n' "$1" "$gw" "$cookie" | nc "$gw" 80 | head -c 16384
}
value(){ sed -n "s|.*<$1>\\(.*\\)</$1>.*|\\1|p" | head -1; }

session=$(wget -T 2 -qO- "$base/webserver/SesTokInfo" 2>/dev/null)
cookie=$(echo "$session" | value SesInfo)
token=$(echo "$session" | value TokInfo)
[ -n "$cookie" ] || generic usb "$2"
case "$cookie$token" in *[!A-Za-z0-9_=/+.-]*) generic usb "$2";; esac
case "$2" in
connect|disconnect)
 path=dialup/mobile-dataswitch
 x=1; [ "$2" = disconnect ] && x=0
 body="<dataswitch>$x</dataswitch>" ;;
automatic|lte|umts)
 path=net/net-mode
 case "$2" in automatic) x=00;; lte) x=03;; umts) x=02;; esac
 cfg=$(get net/net-mode)
 b=$(echo "$cfg" | value NetworkBand); l=$(echo "$cfg" | value LTEBand)
 case "$b$l" in *[!0-9a-fA-F]*) fail;; esac
 [ -n "$b" ] && [ -n "$l" ] || fail
 body="<NetworkMode>$x</NetworkMode><NetworkBand>$b</NetworkBand><LTEBand>$l</LTEBand>" ;;
esac
if [ "$2" != status ]; then
 [ -n "$token" ] || fail
 payload="<request>$body</request>"
 result=$(printf 'POST /api/%s HTTP/1.1\r\nHost: %s\r\nCookie: %s\r\n__RequestVerificationToken: %s\r\nContent-Type: application/xml\r\nReferer: http://%s/html/home.html\r\nConnection: close\r\nContent-Length: %s\r\n\r\n%s' "$path" "$gw" "$cookie" "$token" "$gw" "${#payload}" "$payload" | nc "$gw" 80 | head -c 8192)
 ok=0; [ "$(echo "$result" | value response)" = OK ] && ok=1
 json_add_boolean ok "$ok"; json_add_string code "$(echo "$result" | value code)"; json_dump; exit 0
fi
status=$(get monitoring/status)
[ -n "$(echo "$status" | value ConnectionStatus)" ] || generic usb "$2"
json_add_boolean online 1
fields(){
 raw="$1"; shift
 for key in "$@"; do
  case "$raw" in
   *"<$key>"*"</$key>"*)
    part=${raw#*"<$key>"}
    json_add_string "$key" "${part%%"</$key>"*}" ;;
  esac
 done
}
json_add_string api hilink
fields "$(get device/information)" DeviceName SoftwareVersion HardwareVersion
fields "$(get net/net-mode)" NetworkMode
fields "$(get dialup/mobile-dataswitch)" dataswitch
fields "$status" ConnectionStatus SignalIcon SimStatus RoamingStatus CurrentNetworkType CurrentNetworkTypeEx
fields "$(get net/current-plmn)" FullName
fields "$(get device/signal)" rsrp rsrq rssi sinr pci band
fields "$(get monitoring/traffic-statistics)" CurrentConnectTime CurrentDownload CurrentUpload CurrentDownloadRate CurrentUploadRate TotalDownload TotalUpload
{ echo "$now"; json_dump; } > "$cache"
tail -n +2 "$cache"
MTM_EOF
cat > "$work/modem4g.js" <<'MTM_EOF'
'use strict';
'require view';
'require rpc';
'require poll';

var status4g = rpc.declare({object:'omni.modem4g',method:'status',expect:{'':{}}});
var actions={},busy=false,notice='',selected='',refresh,probeText='',lastProbe=0;
['probe','connect','disconnect','automatic','lte','umts'].forEach(function(k){
 actions[k]=rpc.declare({object:'omni.modem4g',method:k,expect:{'':{}}});
});
function act(k){
 if(busy)return;
 if(k==='disconnect'&&!window.confirm('Отключить мобильный интернет для всех устройств? Доступ к OpenWrt останется.'))return;
 if(['lte','umts','automatic'].indexOf(k)>=0&&!window.confirm('При смене режима связь может прерваться. Если сеть недоступна, верните режим «Авто».'))return;
 busy=true;notice='Выполняю…';var n=document.getElementById('om-note');if(n)n.textContent=notice;
 return actions[k]().then(function(a){
 if(k==='probe'){probeText=a.reachable?'Интернет через 4G доступен':'Нет ответа от 1.1.1.1 через модем';lastProbe=Date.now();notice='';}
 else if(a.ok){notice='Модем принял команду. Статус обновится автоматически.';selected='';lastProbe=0;probeText='';}
 else notice='Команда не выполнена. '+(a.code?'Код модема '+a.code:'Проверьте доступ к модему.');
 }).catch(function(){notice='Не удалось выполнить команду. Проверьте авторизацию LuCI.';}).finally(function(){busy=false;refresh();});
}
function controls(s){
 if(s.api!=='hilink'||!s.dataswitch)return E('div',{'class':'om-box',style:'margin-top:12px'},[
 btn('Проверить интернет',function(){act('probe');}),E('span',{style:'margin-left:12px'},[safe(probeText||'Настройки доступны в панели модема, если она поддерживается')])]);
 var enabled=s.dataswitch==='1',mode={'00':'automatic','02':'umts','03':'lte'}[s.NetworkMode]||'';
 var sel=E('select',{'aria-label':'Режим сети'},['automatic','lte','umts'].map(function(k,i){return E('option',{value:k},['Авто','Только 4G','Только 3G'][i]);}));
 sel.value=selected||mode;sel.onchange=function(){selected=sel.value;};
 function btn(name,fn){return E('button',{'type':'button','class':'btn cbi-button',click:fn},name);}
 return E('section',{'class':'om-box',style:'margin-top:12px;padding:14px 18px'},[
 E('div',{style:'display:flex;flex-wrap:wrap;align-items:center;gap:10px'},[
 btn(enabled?'Отключить интернет':'Подключить интернет',function(){act(enabled?'disconnect':'connect');}),
 btn('Проверить интернет',function(){act('probe');}),
 E('span',{style:'margin-left:auto'},mode?'Режим сети':''),mode?sel:null,mode?btn('Применить',function(){if(sel.value&&sel.value!==mode)act(sel.value);}):null]),
 E('div',{style:'margin-top:10px'},!enabled?'Мобильные данные отключены':s.ConnectionStatus!=='901'?'Ожидание подключения':(probeText||'Проверка соединения…')+(s.via4g?'':' · Основной маршрут через другую сеть')),
 E('small',{id:'om-note',role:'status'},[document.createTextNode(notice)])]);
}
function size(n) {
 if(n==null || n==='') return '—';
 n=Number(n); var u=['Б','КиБ','МиБ','ГиБ'],i=0;
 while(n>=1024 && i<3){ n/=1024;i++; }
 return n.toLocaleString('ru-RU',{maximumFractionDigits:1})+' '+u[i];
}
function duration(n) {
 if(!n)return '—';
 return Math.floor(n/3600)+' ч '+Math.floor(n/60%60)+' мин';
}
function tile(k,v,sub) {
 return E('div',{'class':'om-tile'},[E('small',{},k),E('b',{},[document.createTextNode(String(v||'—'))]),E('small',{},sub)]);
}
function safe(t){return document.createTextNode(String(t||'—'));}
function meter(title,v,detail){
 var level=v==null?'Замер…':v>=90?'Высокая':v>=70?'Средняя':'Низкая';
 var color=v==null?'#90a4ae':v>=90?'#f26667':v>=70?'#edb746':'#27bf91';
 return E('div',{'class':'om-tile'},[
 E('div',{'class':'om-line'},[E('strong',{},title),E('b',{},v==null?'…':v+'%')]),
 E('div',{'class':'om-track'},[E('div',{style:'height:100%;border-radius:8px;background:'+color+';width:'+(v||0)+'%'})]),
 E('small',{'class':'om-line'},[E('span',{},detail),E('span',{},level)])]);
}
function resources(box){
 var sample=rpc.declare({object:'omni.modem4g',method:'resources',expect:{'':{}}}),prev;
 function load(){
  return sample().then(function(s){
   if(!s.ram||!s.total)throw Error();
   var cpu=prev&&s.total-prev.total>0?Math.round(100*(1-(s.idle-prev.idle)/(s.total-prev.total))):null;
   prev=s;
   var used=s.ram-s.available,ram=Math.round(used*100/s.ram);
   box.replaceChildren(meter('Процессор',cpu,'Загрузка всех ядер'),meter('Оперативная память',ram,(used/1024).toFixed(1)+' из '+(s.ram/1024).toFixed(1)+' МиБ · доступно '+(s.available/1024).toFixed(1)));
  }).catch(function(){box.textContent='Не удалось получить показатели роутера';});
 }
 load();poll.add(load,3);
}
var lastTraffic,identity='';
function panel(s){
 if(!s.online)return E('div',{'class':'om-box'},[E('h3',{},'Нет связи с модемом'),E('p',{},'Проверьте USB, интерфейс modem4g и DHCP. У модема и локальной сети должны быть разные подсети.')]);
 var hi=s.api==='hilink',on=s.ConnectionStatus==='901',bars=Math.min(5,Math.max(0,+s.SignalIcon||0));
 var model=s.DeviceName||s.product||s.usb||'',brand=s.brand||'';
 var label=(brand&&model.toLowerCase().indexOf(brand.toLowerCase())<0?brand+' ':'')+model;
 var key=[s.usb,s.gateway,model].join('/');
 if(identity!==key){selected='';lastProbe=0;probeText='';notice='';lastTraffic=null;identity=key;}
 var sig=E('span',{'class':'om-signal'});
 if(s.SignalIcon)for(var i=1;i<=5;i++)sig.appendChild(E('i',{style:'height:'+(i*5+4)+'px;opacity:'+(i<=bars?1:0.22)}));
 var radio=s.radio||(s.CurrentNetworkType==='19'||/^10[01]$/.test(s.CurrentNetworkTypeEx)?'4G LTE':s.CurrentNetworkType==='4'?'3G':'Мобильная сеть');
 var url='http://'+(s.proxy?s.proxy+':8088/html/index.html':s.gateway+'/');
 var now=Date.now();
 if(!hi){
  if(lastTraffic&&now-lastTraffic.time>800){
   s.CurrentDownloadRate=Math.max(0,(s.CurrentDownload-lastTraffic.rx)*1000/(now-lastTraffic.time));
   s.CurrentUploadRate=Math.max(0,(s.CurrentUpload-lastTraffic.tx)*1000/(now-lastTraffic.time));
  }
  lastTraffic={rx:s.CurrentDownload,tx:s.CurrentUpload,time:now};
 }
 function rate(x){return x==null||x===''?'—':size(x)+'/с';}
 var items=[
 E('div',{'class':'om-head'},[
 E('div',{},[E('strong',{},[safe(label)]),E('div',{},[safe((s.FullName||'Оператор неизвестен')+' · '+radio+(s.RoamingStatus==='1'?' · Роуминг':''))])]),
 sig,E('div',{},[E('div',{},[safe(hi?(on?'Подключено':'Нет соединения'):(s.wanStatus||'USB подключён'))]),E('small',{},[safe(s.gateway+' · '+s.device)])]),
 E('a',{'href':url,'target':'_blank','rel':'noopener noreferrer','class':'om-btn'},'Панель модема ↗')]),
 controls(s),
 E('h3',{},hi?'Текущий сеанс · '+duration(s.CurrentConnectTime):'Трафик USB-интерфейса'),
 E('div',{'class':'om-grid'},[
 tile('Приём',rate(s.CurrentDownloadRate),'Получено '+size(s.CurrentDownload)),
 tile('Передача',rate(s.CurrentUploadRate),'Отправлено '+size(s.CurrentUpload))])];
 if(s.rsrp||s.sinr||s.rssi||s.rsrq)items.push(E('h3',{},'Качество связи'),E('div',{'class':'om-grid'},[
 tile('RSRP · уровень сигнала',s.rsrp,'Ближе к нулю — сильнее'),
 tile('SINR · сигнал и шум',s.sinr,'Чем выше, тем лучше'),
 tile('RSRQ · качество сигнала',s.rsrq,'Ближе к нулю — лучше'),
 tile('RSSI · общая мощность',s.rssi,'Включает помехи')]));
 var info=[['USB',s.usb],['Прошивка',s.SoftwareVersion],['Аппаратная версия',s.HardwareVersion],['PCI соты',s.pci],['Диапазон',s.band],['Всего получено',s.TotalDownload&&size(s.TotalDownload)],['Всего отправлено',s.TotalUpload&&size(s.TotalUpload)]];
 items.push(E('div',{'class':'om-info'},info.filter(function(v){return v[1];}).map(function(v){return E('span',{},[E('small',{},v[0]),E('div',{},[safe(v[1])])]);})));
 items.push(E('small',{},'Обновлено в '+new Date().toLocaleTimeString('ru-RU')+' · Модем каждые 10 с · Роутер каждые 3 с'));
 return E('div',{},items);
}

return view.extend({
 render:function(){
 var meters=E('div',{'class':'om-grid om-load'},'Считываю нагрузку…');resources(meters);
 var box=E('div',{},'Проверяю подключение…');
 function update(){
 if(busy||(box.querySelector('select:focus') && !selected))return;
 return status4g().then(function(s){
 if(!s.online||(s.api==='hilink'&&s.ConnectionStatus!=='901')){probeText='';lastProbe=0;}
 if(!busy&&!(box.querySelector('select:focus') && !selected))box.replaceChildren(panel(s));
 if(!busy&&s.online&&s.ConnectionStatus==='901'&&Date.now()-lastProbe>60000){
 lastProbe=Date.now();
 return actions.probe().then(function(r){probeText=r.reachable?'Интернет через 4G доступен':'Нет ответа от 1.1.1.1 через модем';if(!busy&&!(box.querySelector('select:focus') && !selected))box.replaceChildren(panel(s));}).catch(function(){probeText='Проверка недоступна';});
 }
 }).catch(function(){box.replaceChildren(panel({}));});
}
refresh=update;
 update();poll.add(update,10);
 return E('div',{'class':'om-wrap'},[
 E('style',{},'.om-wrap{max-width:980px}.om-wrap h3{margin:24px 0 12px}.om-head,.om-box,.om-tile{padding:20px;border-radius:14px;border:1px solid #8793a53d}.om-head{background:#12354a;color:#fff;display:flex;flex-wrap:wrap;gap:20px;align-items:center}.om-head strong,.om-tile b{font-size:1.35rem;line-height:1.6}.om-head .om-btn{background:#d6f8ea;color:#093e38;border-radius:8px;padding:10px 14px;margin-left:auto;text-decoration:none}.om-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,210px),1fr));gap:12px}.om-tile>*{display:block}.om-wrap small{opacity:.8}.om-wrap p{margin:16px 0}.om-signal{display:flex;align-items:end;gap:3px}.om-signal i{width:5px;border-radius:2px;background:#67e9b9}'),
 E('style',{},'.om-wrap .om-line{display:flex;align-items:center;justify-content:space-between;gap:8px}.om-track{height:8px;border-radius:8px;background:#8793a535;margin:7px 0 11px}.om-info{display:flex;flex-wrap:wrap;gap:12px 24px;margin:20px 0}.om-wrap .om-tile{padding:14px 18px}.om-wrap h3{margin:18px 0 10px}.om-head small{color:white}.om-grid.om-load{grid-template-columns:repeat(auto-fit,minmax(min(100%,290px),1fr))}'),
 E('h2',{},'4G · Мобильный интернет'),box,E('h3',{},'Нагрузка на роутер'),meters]);
 },handleSave:null,handleSaveApply:null,handleReset:null
});
MTM_EOF
cat > "$work/acl.json" <<'MTM_EOF'
{"luci-app-modem4g": {"description": "USB modem and router status", "read": {"ubus": {"omni.modem4g": ["status", "probe", "resources"]}}, "write": {"ubus": {"omni.modem4g": ["connect", "disconnect", "automatic", "lte", "umts"]}}}}
MTM_EOF
cat > "$work/menu.json" <<'MTM_EOF'
{"admin/network/modem4g":{"title":"4G","order":16,"action":{"type":"view","path":"modem4g"},"depends":{"acl":["luci-app-modem4g"]}}}
MTM_EOF
cat > "$work/autonet" <<'MTM_EOF'
#!/bin/sh
(
# One USB-Ethernet modem. Never take over an interface already in use.
[ "$ACTION" = add ] || exit 0
d="$INTERFACE"
case "$d" in ''|*[!a-zA-Z0-9_-]*) exit 0;; esac
p=/sys/class/net/$d/device
[ -f "$p/../idVendor" ] || exit 0
case "$(basename "$(readlink -f "$p/driver")")" in cdc_ether|rndis_host|cdc_ncm) ;; *) exit 0;; esac
case "$(cat "$p/../idVendor")" in 12d1|19d2|1bbb|05c6|2c7c|2cb7|2dee|0e8d) ;; *) exit 0;; esac
[ "$(uci -q get network.modem4g.mtm_auto)" = 1 ] || exit 0
[ -z "$(uci changes network)" ] || exit 0
old=$(uci -q get network.modem4g.device)
[ "$d" != "$old" ] || exit 0
[ -z "$old" ] || [ ! -e "/sys/class/net/$old" ] || exit 0
uci show network | grep -Fq "'$d'" && exit 0
[ ! -e "/sys/class/net/$d/master" ] || exit 0
uci set network.modem4g.device="$d" && uci commit network && ubus call network reload >/dev/null
)
MTM_EOF
cat > "$work/lanaddr" <<'MTM_EOF'
#!/bin/sh
# Use a separate LAN address so LuCI cookies never go to the modem.
pick_address() {
 local start limit candidate reserved
 [ "$(uci -q get dhcp.lan.interface)" = lan ] || return 1
 [ "$(uci -q get dhcp.lan.ignore)" != 1 ] || return 1
 start=$(uci -q get dhcp.lan.start) || return 1
 limit=$(uci -q get dhcp.lan.limit) || return 1
 reserved=$(uci -q show dhcp | grep -F '.ip=')
 for candidate in $(awk -v ip="$lanip" -v mask="$mask" -v s="$start" -v n="$limit" 'BEGIN{
  if(mask !~ /^(24|25|26|27|28)$/ || s !~ /^[0-9]+$/ || n !~ /^[0-9]+$/ || n<1)exit
  split(ip,a,"."); size=2^(32-mask); base=int(a[4]/size)*size
  for(i=0;i<size-2;i++){
   h=1+((7+i)%(size-2))
   if(h+base!=a[4] && (h<s || h>=s+n)) print a[1]"."a[2]"."a[3]"."(base+h)
  }
 }' | head -5); do
  echo "$reserved" | grep -Fwq "$candidate" && continue
  ip -4 route get "$candidate" | grep -Fq "$candidate dev $lan " || continue
  ping -I "$lan" -c1 -W1 "$candidate" >/dev/null 2>&1 && continue
  # Even hosts blocking ICMP answer ARP. Require failed neighbour resolution.
  sleep 3
  ip neigh show dev "$lan" | awk -v ip="$candidate" '$1==ip && $NF=="FAILED"{ok=1} END{exit !ok}' || continue
  echo "$candidate"
  return 0
 done
 return 1
}
MTM_EOF
cat > "$work/iface" <<'MTM_EOF'
#!/bin/sh
case "$INTERFACE:$ACTION" in
 lan:ifup|modemui:ifup|modem4g:ifup|modem4g:ifupdate) /etc/init.d/omni4g restart ;;
 lan:ifdown|modemui:ifdown|modem4g:ifdown) /etc/init.d/omni4g stop ;;
esac
MTM_EOF
cat > "$work/proxy" <<'MTM_EOF'
#!/bin/sh /etc/rc.common
START=98
USE_PROCD=1
start_service(){
 . /usr/lib/omni4g/detect
 find_modem || return 0
 [ "$vid" = 12d1 ] || return 0
 lanstate=$(ifstatus lan) || return 0
 lan=$(echo "$lanstate" | jsonfilter -e '@.l3_device')
 lanip=$(echo "$lanstate" | jsonfilter -e '@["ipv4-address"][0].address')
 mask=$(echo "$lanstate" | jsonfilter -e '@["ipv4-address"][0].mask')
 [ -n "$lan" ] && [ -n "$lanip" ] || return 0
 if uci -q get network.modemui >/dev/null; then
  bind=$(uci -q get network.modemui.ipaddr)
  case "$bind" in ''|*[!0-9.]*) return 0;; esac
  ip -4 addr show dev "$lan" | grep -Fq "inet $bind/32 " || return 0
 else
  . /usr/lib/omni4g/lanaddr
  bind=$(pick_address) || return 0
  ip addr add "$bind/32" dev "$lan" || return 0
  echo "$bind $lan" >/var/run/omni4g-alias
 fi
 cat > /var/run/omni4g.conf <<EOF
server.modules = ("mod_proxy")
server.bind = "$bind"
server.port = 8088
server.document-root = "/usr/lib/omni4g/empty"
server.username = "nobody"
server.groupname = "nogroup"
server.max-connections = 16
server.max-fds = 192
server.max-request-size = 2048
server.upload-dirs = ("/tmp")
\$HTTP["host"] == "$bind:8088" {
 proxy.server = ( "" => ( ( "host" => "$gw", "port" => 80 ) ) )
 proxy.header = ( "map-host-request" => ( "-" => "$gw" ), "map-host-response" => ( "$gw" => "-" ) )
}
EOF
 /usr/lib/omni4g/lighttpd -tt -m /usr/lib/omni4g -f /var/run/omni4g.conf || { stop_service; return 1; }
 procd_open_instance
 procd_set_param command /usr/lib/omni4g/lighttpd -D -m /usr/lib/omni4g -f /var/run/omni4g.conf
 procd_set_param respawn 3600 5 3
 procd_set_param stderr 1
 procd_close_instance
 echo "$gw $bind" >/var/run/omni4g-proxy
}
stop_service(){
 rm -f /var/run/omni4g-proxy /var/run/mtm4g/status
 if [ -s /var/run/omni4g-alias ]; then
  read -r addr dev </var/run/omni4g-alias
  ip addr del "$addr/32" dev "$dev" 2>/dev/null || true
  rm -f /var/run/omni4g-alias
 fi
}
MTM_EOF
for f in modem4g detect autonet proxy lanaddr iface; do sh -n "$work/$f"; done
put(){
 if [ -e "$2" ] && [ ! -e "/usr/lib/omni4g/backup-$1" ] && ! cmp -s "$work/$1" "$2"; then cp "$2" "/usr/lib/omni4g/backup-$1"; chmod 600 "/usr/lib/omni4g/backup-$1"; fi
 cp "$work/$1" "$2.tmp"
 chmod "$3" "$2.tmp"
 mv "$2.tmp" "$2"
}
put detect /usr/lib/omni4g/detect 644
put modem4g /usr/libexec/rpcd/omni.modem4g 755
put modem4g.js /www/luci-static/resources/view/modem4g.js 644
put menu.json /usr/share/luci/menu.d/luci-app-modem4g.json 644
put acl.json /usr/share/rpcd/acl.d/luci-app-modem4g.json 644
if [ "$mode" != --ui-only ]; then
 if [ -n "$(uci changes network)$(uci changes firewall)" ]; then
  echo 'Pending UCI changes. Skipping network setup.'
 elif ! uci -q get network.modem4g >/dev/null; then
  zone=$(uci show firewall | sed -n "s/^firewall\.\([^.=]*\)\.name='wan'$/\1/p" | head -1)
  if [ -n "$zone" ]; then
   uci set network.modem4g=interface
   uci set network.modem4g.proto=dhcp
   uci set network.modem4g.metric=30
   uci set network.modem4g.mtm_auto=1
   case " $(uci -q get "firewall.$zone.network" || true) " in *" modem4g "*) ;; *) uci add_list "firewall.$zone.network=modem4g";; esac
   uci commit firewall
   uci commit network
   /etc/init.d/firewall reload
  else echo 'No wan firewall zone. Configure modem4g manually.'; fi
 fi
 put autonet /etc/hotplug.d/net/95-mtm4g 755
 for d in /sys/class/net/*; do ACTION=add INTERFACE=$(basename "$d") sh /etc/hotplug.d/net/95-mtm4g; done
 # Keep existing private binaries on small systems. Do not start a second HTTP server on port 80.
 if [ ! -x /usr/lib/omni4g/lighttpd ] || [ ! -f /usr/lib/omni4g/mod_proxy.so ]; then
  if [ ! -f /usr/lib/lighttpd/mod_proxy.so ]; then
   if command -v apk >/dev/null; then
    apk add --no-scripts lighttpd lighttpd-mod-proxy || echo 'Proxy packages unavailable'
   else
    fresh=0
    [ -e /etc/init.d/lighttpd ] || fresh=1
    (opkg update && opkg install lighttpd lighttpd-mod-proxy) || echo 'Proxy packages unavailable'
    if [ "$fresh" = 1 ] && [ -x /etc/init.d/lighttpd ]; then
     /etc/init.d/lighttpd stop || true
     /etc/init.d/lighttpd disable || true
    fi
   fi
  fi
  if [ -x /usr/sbin/lighttpd ] && [ -f /usr/lib/lighttpd/mod_proxy.so ]; then
   ln -sf /usr/sbin/lighttpd /usr/lib/omni4g/lighttpd
   ln -sf /usr/lib/lighttpd/mod_proxy.so /usr/lib/omni4g/mod_proxy.so
  fi
 fi
 if [ -x /usr/lib/omni4g/lighttpd ] && [ -f /usr/lib/omni4g/mod_proxy.so ]; then
  mkdir -p /usr/lib/omni4g/empty
  put lanaddr /usr/lib/omni4g/lanaddr 644
  put iface /etc/hotplug.d/iface/96-mtm-proxy 755
  put proxy /etc/init.d/omni4g 755
  /etc/init.d/omni4g enable
  /etc/init.d/omni4g restart || echo 'Using direct modem access'
 else
  echo 'No local proxy. Using direct modem access.'
 fi
fi
rm -f /tmp/luci-indexcache.*.json
/etc/init.d/rpcd reload
echo '4G-MTM installed. LuCI > Network > 4G. Refresh with Ctrl+F5.'
