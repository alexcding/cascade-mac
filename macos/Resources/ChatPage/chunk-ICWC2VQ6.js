import{n as b}from"./chunk-4SPICVC4.js";import{a as p}from"./chunk-ESQC75TZ.js";import{b as L}from"./chunk-IYWUY3VA.js";var R=L(O=>{"use strict";var v=p(),m=b();function V(e,r){return e===r&&(e!==0||1/e===1/r)||e!==e&&r!==r}var M=typeof Object.is=="function"?Object.is:V,y=m.useSyncExternalStore,U=v.useRef,x=v.useEffect,F=v.useMemo,D=v.useDebugValue;O.useSyncExternalStoreWithSelector=function(e,r,t,_,s){var u=U(null);if(u.current===null){var n={hasValue:!1,value:null};u.current=n}else n=u.current;u=F(function(){function l(o){if(!A){if(A=!0,E=o,o=_(o),s!==void 0&&n.hasValue){var i=n.value;if(s(i,o))return a=i}return a=o}if(i=a,M(E,o))return i;var S=_(o);return s!==void 0&&s(i,S)?(E=o,i):(E=o,a=S)}var A=!1,E,a,d=t===void 0?null:t;return[function(){return l(r())},d===null?void 0:function(){return l(d())}]},[r,t,_,s]);var c=y(e,u[0],u[1]);return x(function(){n.hasValue=!0,n.value=c},[c]),D(c),c}});var g=L((k,C)=>{"use strict";C.exports=R()});var N="synara:native-surface-occlusion-sync";function f(){typeof window>"u"||window.dispatchEvent(new Event(N))}function w(e){if(!e)return;let r=new ResizeObserver(f),t=new MutationObserver(f);return r.observe(e),t.observe(e,{attributes:!0}),f(),()=>{r.disconnect(),t.disconnect(),f()}}var j="bg-foreground/2",T="transition-colors hover:bg-[var(--color-background-elevated-secondary)]",z=`${T} hover:text-foreground`,h="text-[var(--color-text-foreground-tertiary)]",G="var(--color-text-foreground-tertiary)",H="app-glass-raised",X="app-popup-surface";export{f as a,w as b,j as c,T as d,h as e,G as f,H as g,X as h,g as i};
/*! Bundled license information:

use-sync-external-store/cjs/use-sync-external-store-shim/with-selector.production.js:
  (**
   * @license React
   * use-sync-external-store-shim/with-selector.production.js
   *
   * Copyright (c) Meta Platforms, Inc. and affiliates.
   *
   * This source code is licensed under the MIT license found in the
   * LICENSE file in the root directory of this source tree.
   *)
*/
