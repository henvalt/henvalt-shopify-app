(() => {
 'use strict';
 const button=document.getElementById('install-app'),status=document.getElementById('install-status'),update=document.getElementById('update-app');
 if(!button||!status||!update)return;
 let promptEvent=null,applying=false;
 const standalone=()=>window.matchMedia('(display-mode: standalone)').matches||navigator.standalone===true;
 const say=text=>{status.textContent=text;};
 if(standalone()){button.hidden=true;say('Installed workspace');}
 else{
  button.hidden=false;
  button.addEventListener('click',async()=>{
   if(!promptEvent){say('Use your browser menu to install HENVALT or Add to Home Screen. On iOS, open Safari Share and choose Add to Home Screen.');return;}
   const p=promptEvent;promptEvent=null;
   try{await p.prompt();const choice=await p.userChoice;say(choice.outcome==='accepted'?'Installation requested.':'Installation dismissed.');}catch{say('Installation unavailable. Use your browser menu.');}
  });
 }
 window.addEventListener('beforeinstallprompt',event=>{event.preventDefault();promptEvent=event;if(!standalone())button.hidden=false;});
 window.addEventListener('appinstalled',()=>{button.hidden=true;promptEvent=null;say('HENVALT installed.');});
 if(!window.isSecureContext||!('serviceWorker'in navigator))return;
 navigator.serviceWorker.addEventListener('controllerchange',()=>{if(applying)location.reload();});
 navigator.serviceWorker.register('/sw.js',{scope:'/',updateViaCache:'none'}).then(reg=>{
  const offer=()=>{if(reg.waiting&&navigator.serviceWorker.controller){update.hidden=false;say('A new workspace version is available. Finish your work before updating.');}};
  offer();
  reg.addEventListener('updatefound',()=>{const installing=reg.installing;installing?.addEventListener('statechange',offer);});
  update.addEventListener('click',()=>{if(!reg.waiting)return;applying=true;update.disabled=true;reg.waiting.postMessage({type:'HENVALT_APPLY_UPDATE'});});
 }).catch(()=>say('Offline fallback could not be enabled. Online workspace remains available.'));
})();
