(function(root){
'use strict';
const EARLY_BIRD_END=Date.parse('2027-06-01T00:00:00-07:00');
function remaining(now=Date.now()){
 const seconds=Math.max(0,Math.floor((EARLY_BIRD_END-now)/1000));
 return {days:Math.floor(seconds/86400),hours:Math.floor(seconds/3600)%24,minutes:Math.floor(seconds/60)%60,seconds:seconds%60,expired:now>=EARLY_BIRD_END};
}
function quote(drivers,licenses,crew,now=Date.now()){
 if(![drivers,licenses,crew].every(Number.isSafeInteger)||drivers<4||licenses<0||licenses>drivers||crew<0)throw new Error('Enter whole numbers: at least four drivers, licenses between zero and the driver count, and zero or more crew.');
 const entry=now<EARLY_BIRD_END?2300:2500;
 const extraDrivers=(drivers-4)*100,licenseFees=licenses*100,crewFees=crew*75;
 const total=entry+extraDrivers+licenseFees+crewFees;
 if(!Number.isSafeInteger(total))throw new Error('Please check the quantities.');
 return {entry,extraDrivers,licenseFees,crewFees,total};
}
if(typeof module!=='undefined')module.exports={EARLY_BIRD_END,remaining,quote};
if(!root.document)return;
const $=id=>document.getElementById(id), money=n=>new Intl.NumberFormat('en-US',{style:'currency',currency:'USD',maximumFractionDigits:0}).format(n);
function update(){
 const left=remaining();
 for(const key of ['days','hours','minutes','seconds'])$(key).textContent=String(left[key]).padStart(2,'0');
 $('offer-label').textContent=left.expired?'Regular registration rate':'Early-bird registration ends in';
 $('headline-price').textContent=left.expired?'$2,500':'$2,300';
 $('entry-label').textContent=left.expired?'Regular team entry':'Early-bird team entry';
 $('countdown').hidden=left.expired;
 $('savings-note').hidden=left.expired;
 $('deadline-note').textContent=left.expired?'Early-bird pricing has ended. The regular team entry is $2,500.':'Early bird ends May 31, 2027 at 11:59 p.m. Pacific. Regular pricing begins June 1.';
 try{
  const q=quote($('drivers').valueAsNumber,$('licenses').valueAsNumber,$('crew').valueAsNumber);
  for(const key of ['entry','extraDrivers','licenseFees','crewFees','total'])$(key).textContent=money(q[key]);
  $('quote-error').textContent='';$('review').disabled=false;
 }catch(e){$('quote-error').textContent=e.message;$('total').textContent='Check quantities';$('review').disabled=true;}
}
$('registration-form').addEventListener('input',()=>{$('review-result').hidden=true;update();});
$('registration-form').addEventListener('submit',e=>{
 e.preventDefault();update();if($('review').disabled)return;
 $('review-result').textContent='Your estimated total is '+$('total').textContent+'. Payments are not open yet. No registration has been submitted, no race number has been reserved, and no payment has been collected. You can create or update your Team Paddock profile while registration is being prepared.';
 $('review-result').hidden=false;$('review-result').focus();
});
update();setInterval(update,1000);
})(globalThis);
