 #import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include "imgui.h"
#include "imgui_internal.h"
#include "imgui_impl_metal.h"
#include "font.hpp"
#include "logo.hpp"
#include <vector>
#include <string>
#include <cmath>
#include <cstdio>
#include <functional>
#include <unordered_map>
#include <mach-o/dyld.h>
#include <cstring>
#include <libkern/OSCacheControl.h>
#include <dlfcn.h>

// ===== Состояния =====
static bool g_bunnyhop = false, g_norecoil = false, g_wallbang = false;
static bool g_fast_fire = false, g_antiaim = false, g_silent_aim = false, g_esp = false;
static bool g_esp_box = true, g_esp_health = true, g_esp_nickname = true;
static bool g_offscreen = false, g_internal = false;
static bool g_simple_switch = false, g_auto_strafe = false, g_fast_drop = false;
static int  g_slider = 0;
static int  g_slider2 = 0;
static int  g_esp_dist = 150;
static ImVec4 g_col1 = ImVec4(1,0,0,1), g_col2 = ImVec4(0,1,0,1);
static int g_bhop_speed = 150;

static CGPoint g_touchScreenPos = CGPointZero;

namespace hooks {
    static uintptr_t g_base = 0;
    static bool g_ready = false;
    static double c_t = 0;
    
    // Статистика для дебага
    static bool il2cpp_api_loaded = false;
    static int api_resolved = 0;
    static int rva_used = 0;
    static int hook_calls = 0;  // Сколько раз хук вызвался
    static int chain_ok = 0;    // Сколько раз цепочка прошла
    static int chain_fail = 0;  // Сколько раз обрыв
    
    typedef void* (*ClassFromName_t)(void*, const char*, const char*);
    typedef void* (*GetMethod_t)(void*, const char*, int);
    typedef void* (*MethodPtr_t)(void*);
    typedef void* (*GetField_t)(void*, const char*);
    typedef uint32_t (*FieldOffset_t)(void*);
    typedef void* (*StaticData_t)(void*);
    typedef void (*Filter_t)(void*, void*);
    
    static ClassFromName_t _cf;
    static GetMethod_t _gm;
    static MethodPtr_t _mp;
    static GetField_t _gf;
    static FieldOffset_t _fo;
    static StaticData_t _sd;
    static Filter_t orig_filter = nullptr;
    
    static uint32_t o_pc_player = 0, o_pc_weap = 0;
    static uint32_t o_gc_recoil = 0, o_gc_int = 0;
    static uint32_t o_pi_jump = 0, o_pi_fire = 0;
    
    static const uint32_t PI_IS_TO_JUMP = 0x23;
    static const uint32_t PI_IS_TO_FIRE = 0x22;
    
    // RVA из dump.cs
    static const uintptr_t RVA_SET_INPUTS = 0x1DA51F4;
    static const uintptr_t RVA_GET_INSTANCE = 0x1F061E8;
    static const uintptr_t RVA_GET_WEAPON = 0x1DB2234;
    
    static uintptr_t ptr_set_inputs = 0, ptr_get_inst = 0, ptr_get_weapon = 0;
    static uintptr_t c_player=0, c_weap=0, c_gun=0;
    
    // Лог в файл
    static FILE* log_f = nullptr;
    static void log(const char* fmt, ...) {
        if (!log_f) {
            const char* p = "/var/mobile/Containers/Data/Application/";
            // Пробуем несколько путей
            const char* paths[] = {
                "/var/mobile/Containers/Data/Application/standleo_cheat.log",
                "/tmp/standleo_cheat.log"
            };
            for (auto& path : paths) {
                log_f = fopen(path, "w");
                if (log_f) break;
            }
        }
        if (!log_f) return;
        va_list args;
        va_start(args, fmt);
        vfprintf(log_f, fmt, args);
        va_end(args);
        fprintf(log_f, "\n");
        fflush(log_f);
    }
    
    static uintptr_t find_base() {
        for (uint32_t i = 0; i < _dyld_image_count(); i++) {
            const char* n = _dyld_get_image_name(i);
            if (n && strstr(n, "UnityFramework"))
                return (uintptr_t)_dyld_get_image_header(i);
        }
        return 0;
    }
    
    static bool valid(uintptr_t p) { return p > 0x100000000ull && p < 0x7fffffffffull; }
    template<typename T> static T rd(uintptr_t a) { return valid(a)?*(T*)a:T(0); }
    template<typename T> static bool wr(uintptr_t a, T v) { if(!valid(a)) return false; *(T*)a=v; return true; }
    
    static bool inline_hook(uintptr_t target, uintptr_t hook, uintptr_t* orig) {
        log("[Hook] Trying to hook 0x%lx", (unsigned long)target);
        if(!valid(target)) {
            log("[Hook] FAIL: invalid target");
            return false;
        }
        vm_size_t ps=4096; uintptr_t pg=target&~(ps-1);
        kern_return_t kr = vm_protect(mach_task_self(),pg,ps,false,VM_PROT_READ|VM_PROT_WRITE|VM_PROT_EXECUTE);
        if(kr!=KERN_SUCCESS) {
            log("[Hook] FAIL: vm_protect error %d", kr);
            return false;
        }
        uint8_t ob[16]; memcpy(ob,(void*)target,16);
        uint32_t* c=(uint32_t*)target;
        c[0]=0x58000050; c[1]=0xD61F0200; *(uintptr_t*)(c+2)=hook;
        uintptr_t tr=(uintptr_t)malloc(64); memcpy((void*)tr,ob,16);
        c=(uint32_t*)(tr+16); c[0]=0x58000050; c[1]=0xD61F0200; *(uintptr_t*)(c+2)=target+16;
        if(orig)*orig=tr;
        vm_protect(mach_task_self(),pg,ps,false,VM_PROT_READ|VM_PROT_EXECUTE);
        sys_icache_invalidate((void*)target,16); sys_icache_invalidate((void*)tr,32);
        log("[Hook] SUCCESS at 0x%lx, orig=0x%lx", (unsigned long)target, (unsigned long)tr);
        return true;
    }
    
    static uint32_t resolve_field(const char* ns, const char* cls, const char* fld) {
        if(!_cf||!_gf||!_fo) return 0;
        void* k=_cf(nullptr,ns,cls); if(!k) return 0;
        void* f=_gf(k,fld); if(!f) return 0;
        return _fo(f);
    }
    
    static uintptr_t resolve_method(const char* ns, const char* cls, const char* m, int args) {
        if(!_cf||!_gm||!_mp) return 0;
        void* k=_cf(nullptr,ns,cls); if(!k) return 0;
        void* mm=_gm(k,m,args); if(!mm) return 0;
        return (uintptr_t)_mp(mm);
    }
    
    static void init_il2cpp() {
        log("[Init] Starting il2cpp init...");
        void* h = dlopen("UnityFramework", RTLD_NOW);
        if (!h) h = dlopen(nullptr, RTLD_NOW);
        if (!h) {
            log("[Init] FAIL: dlopen failed");
            return;
        }
        log("[Init] dlopen OK, handle=0x%lx", (unsigned long)h);
        
        _cf=(ClassFromName_t)dlsym(h,"il2cpp_class_from_name");
        _gm=(GetMethod_t)dlsym(h,"il2cpp_class_get_method_from_name");
        _mp=(MethodPtr_t)dlsym(h,"il2cpp_method_get_pointer");
        _gf=(GetField_t)dlsym(h,"il2cpp_class_get_field_from_name");
        _fo=(FieldOffset_t)dlsym(h,"il2cpp_field_get_offset");
        _sd=(StaticData_t)dlsym(h,"il2cpp_class_get_static_field_data");
        
        il2cpp_api_loaded = (_cf && _gm && _mp && _gf && _fo) ? true : false;
        log("[Init] il2cpp API: %s", il2cpp_api_loaded?"LOADED":"NOT FOUND");
        log("[Init] _cf=0x%lx _gm=0x%lx _mp=0x%lx", (unsigned long)_cf, (unsigned long)_gm, (unsigned long)_mp);
        
        // Пробуем API
        if(il2cpp_api_loaded) {
            void* test = _cf(nullptr, "UnityEngine", "GameObject");
            log("[Init] Test GameObject: 0x%lx", (unsigned long)test);
            
            if (test) {
                ptr_set_inputs=resolve_method("Axlebolt.Standoff.Player","PlayerController","SetInputs",2);
                ptr_get_inst=resolve_method("Axlebolt.Standoff.Controls","PlayerControls","get_Instance",0);
                ptr_get_weapon=resolve_method("Axlebolt.Standoff.Player.Weaponry","WeaponryController","get_CurrentWeapon",0);
                
                o_pc_player=resolve_field("Axlebolt.Standoff.Controls","PlayerControls","_playerController");
                o_pc_weap=resolve_field("Axlebolt.Standoff.Player","PlayerController","_weaponryController");
                o_gc_recoil=resolve_field("Axlebolt.Standoff.Inventory.Gun","GunController","_recoilMult");
                o_gc_int=resolve_field("Axlebolt.Standoff.Inventory.Gun","GunController","_fireInterval");
                
                api_resolved = 0;
                if(ptr_set_inputs) api_resolved++;
                if(ptr_get_inst) api_resolved++;
                if(ptr_get_weapon) api_resolved++;
                
                log("[Init] API resolved: %d/3 (SetInputs=0x%lx, Instance=0x%lx, Weapon=0x%lx)",
                    api_resolved, (unsigned long)ptr_set_inputs, (unsigned long)ptr_get_inst, (unsigned long)ptr_get_weapon);
                
                if(api_resolved == 3) {
                    log("[Init] All resolved via API, no RVA fallback needed");
                    return;
                }
            }
        }
        
        // FALLBACK: RVA
        log("[Init] Using RVA fallback...");
        rva_used = 1;
        
        uintptr_t old_set = ptr_set_inputs;
        uintptr_t old_inst = ptr_get_inst;
        uintptr_t old_weap = ptr_get_weapon;
        
        if(!ptr_set_inputs) ptr_set_inputs = g_base + RVA_SET_INPUTS;
        if(!ptr_get_inst) ptr_get_inst = g_base + RVA_GET_INSTANCE;
        if(!ptr_get_weapon) ptr_get_weapon = g_base + RVA_GET_WEAPON;
        
        // Offsets из dump.cs
        if(!o_pc_player) o_pc_player = 0x28;
        if(!o_pc_weap) o_pc_weap = 0x98;
        if(!o_gc_recoil) o_gc_recoil = 0x1A0;
        if(!o_gc_int) o_gc_int = 0xD8;
        
        log("[Init] RVA fallback: SetInputs 0x%lx->0x%lx, Instance 0x%lx->0x%lx, Weapon 0x%lx->0x%lx",
            (unsigned long)old_set, (unsigned long)ptr_set_inputs,
            (unsigned long)old_inst, (unsigned long)ptr_get_inst,
            (unsigned long)old_weap, (unsigned long)ptr_get_weapon);
    }
    
    // Хук на SetInputs
    typedef void (*SetInputs_t)(void*, void*, float);
    static SetInputs_t orig_set_inputs = nullptr;
    
    static void hk_set_inputs(void* pc, void* inputs, float dt) {
        hook_calls++;
        if(hook_calls <= 10) {
            log("[Hook] SetInputs called #%d, pc=0x%lx, inputs=0x%lx", 
                hook_calls, (unsigned long)pc, (unsigned long)inputs);
        }
        
        if(orig_set_inputs) orig_set_inputs(pc, inputs, dt);
        
        if(inputs && valid((uintptr_t)inputs)) {
            uintptr_t i=(uintptr_t)inputs;
            uint32_t j=o_pi_jump?o_pi_jump:PI_IS_TO_JUMP;
            uint32_t f=o_pi_fire?o_pi_fire:PI_IS_TO_FIRE;
            if(g_bunnyhop) *(bool*)(i+j)=true;
            if(g_wallbang) *(bool*)(i+f)=true;
        }
    }
    
    static uintptr_t get_inst() { 
        if(!ptr_get_inst) return 0; 
        uintptr_t r = ((uintptr_t(*)())ptr_get_inst)();
        if(hook_calls <= 5) log("[Cache] get_Instance() = 0x%lx", (unsigned long)r);
        return r;
    }
    
    static uintptr_t get_weapon(uintptr_t weap_ctrl) { 
        if(!ptr_get_weapon||!valid(weap_ctrl)) return 0; 
        uintptr_t r = ((uintptr_t(*)(uintptr_t))ptr_get_weapon)(weap_ctrl);
        if(hook_calls <= 5) log("[Cache] get_Weapon(0x%lx) = 0x%lx", (unsigned long)weap_ctrl, (unsigned long)r);
        return r;
    }
    
    static void cache() {
        double now=ImGui::GetTime(); if(now-c_t<0.5) return; c_t=now;
        
        uintptr_t ctl=get_inst();
        if(!valid(ctl)) {
            chain_fail++;
            if(chain_fail <= 5) log("[Cache] FAIL: Instance invalid 0x%lx", (unsigned long)ctl);
            c_player = c_weap = c_gun = 0;
            return;
        }
        
        c_player=rd<uintptr_t>(ctl+o_pc_player);
        if(!valid(c_player)) {
            chain_fail++;
            if(chain_fail <= 5) log("[Cache] FAIL: Player invalid 0x%lx (offset 0x%x)", (unsigned long)c_player, o_pc_player);
            c_weap = c_gun = 0;
            return;
        }
        
        c_weap=rd<uintptr_t>(c_player+o_pc_weap);
        if(!valid(c_weap)) {
            chain_fail++;
            if(chain_fail <= 5) log("[Cache] FAIL: Weaponry invalid 0x%lx (offset 0x%x)", (unsigned long)c_weap, o_pc_weap);
            c_gun = 0;
            return;
        }
        
        c_gun=get_weapon(c_weap);
        if(!valid(c_gun)) {
            chain_fail++;
            if(chain_fail <= 5) log("[Cache] FAIL: Gun invalid 0x%lx", (unsigned long)c_gun);
            return;
        }
        
        chain_ok++;
        if(chain_ok <= 3) log("[Cache] OK: Player=0x%lx, Weaponry=0x%lx, Gun=0x%lx", 
                              (unsigned long)c_player, (unsigned long)c_weap, (unsigned long)c_gun);
    }
    
    static void norecoil() {
        if(!g_norecoil||!valid(c_gun)) return;
        wr<float>(c_gun+o_gc_recoil,0.f);
    }
    
    static void fastfire() {
        if(!g_fast_fire||!valid(c_gun)) return;
        wr<float>(c_gun+o_gc_int,0.01f);
    }
    
    static void init() {
        if(g_ready) return;
        g_base=find_base(); 
        g_ready=(g_base!=0);
        log("[Init] Base=0x%lx, Ready=%d", (unsigned long)g_base, g_ready);
        
        if(g_ready) {
            init_il2cpp();
            if(ptr_set_inputs && valid(ptr_set_inputs)) {
                log("[Init] Hooking SetInputs at 0x%lx (RVA=0x%lx)", 
                    (unsigned long)ptr_set_inputs, (unsigned long)(ptr_set_inputs - g_base));
                inline_hook(ptr_set_inputs,(uintptr_t)hk_set_inputs,(uintptr_t*)&orig_set_inputs);
            } else {
                log("[Init] FAIL: SetInputs not resolved");
            }
        }
    }
    
    static void update() {
        if(!g_ready) init(); 
        if(!g_ready) return;
        cache(); 
        norecoil(); 
        fastfire();
    }
}

// ===== Аниматор =====
static float anim_f(ImGuiID id, float target, float dur = 0.10f) {
    static std::unordered_map<ImGuiID,float> m;
    float& cur = m[id];
    float t = ImClamp(ImGui::GetIO().DeltaTime / dur, 0.0f, 1.0f);
    cur += (target - cur) * t;
    if (fabsf(cur - target) < 0.001f) cur = target;
    return cur;
}
static ImVec4 anim_v(ImGuiID id, ImVec4 target, float dur = 0.10f) {
    static std::unordered_map<ImGuiID,ImVec4> m;
    ImVec4& c = m[id];
    float t = ImClamp(ImGui::GetIO().DeltaTime / dur, 0.0f, 1.0f);
    c.x += (target.x-c.x)*t; c.y += (target.y-c.y)*t;
    c.z += (target.z-c.z)*t; c.w += (target.w-c.w)*t;
    return c;
}

static ImFont* logo_font = nullptr;

// ===== internal_toggle =====
static bool internal_toggle(const char* label, bool* v) {
    ImGuiWindow* w = ImGui::GetCurrentWindow();
    if (w->SkipItems) return false;
    const ImGuiStyle& st = ImGui::GetStyle();
    const ImGuiID id = w->GetID(label);
    const ImVec2 ls = ImGui::CalcTextSize(label, NULL, true);
    const float sq = ImGui::GetFrameHeight();
    const ImVec2 pos = w->DC.CursorPos;
    const float width = ImGui::GetContentRegionAvail().x;
    const ImRect total_bb(pos, pos + ImVec2(width, ls.y + st.FramePadding.y*2));
    ImGui::ItemSize(total_bb, st.FramePadding.y);
    if (!ImGui::ItemAdd(total_bb, id)) return false;
    bool hovered, held;
    bool pressed = ImGui::ButtonBehavior(total_bb, id, &hovered, &held);
    if (pressed) *v = !(*v);
    const ImRect check_bb(ImVec2(total_bb.Max.x - sq*2 + 10, total_bb.Min.y + 2), total_bb.Max - ImVec2(0,2));
    float main = anim_f(id, *v?1.f:0.f);
    ImVec4 pill = anim_v(id+1, *v ? ImVec4(0,0,0,1) : ImVec4(55/255.f,55/255.f,66/255.f,1));
    ImVec4 text = anim_v(id+2, (*v||hovered) ? ImVec4(1,1,1,1) : ImVec4(155/255.f,155/255.f,155/255.f,1));
    ImVec4 outl = anim_v(id+3, *v ? ImVec4(1,1,1,1) : ImVec4(55/255.f,55/255.f,66/255.f,1));
    ImVec4 bg   = anim_v(id+4, *v ? ImVec4(25/255.f,25/255.f,25/255.f,1) : ImVec4(25/255.f,25/255.f,25/255.f,0));
    ImDrawList* d = w->DrawList;
    int vs = d->VtxBuffer.Size;
    d->AddRectFilled(check_bb.Min, check_bb.Max, ImGui::ColorConvertFloat4ToU32(bg), 666);
    int ve = d->VtxBuffer.Size;
    if (ve>vs) ImGui::ShadeVertsLinearColorGradientKeepAlpha(d,vs,ve,check_bb.Min,check_bb.Max,IM_COL32(218,221,216,255),IM_COL32(234,193,251,255));
    d->AddRect(check_bb.Min, check_bb.Max, ImGui::ColorConvertFloat4ToU32(outl), 666);
    d->AddCircleFilled(ImVec2(check_bb.Min.x + 8 + 14*main, check_bb.GetCenter().y), 5, ImGui::ColorConvertFloat4ToU32(pill), 200);
    ImGui::PushStyleColor(ImGuiCol_Text, text);
    if (ls.x>0) ImGui::RenderText(total_bb.Min, label);
    ImGui::PopStyleColor();
    return pressed;
}

// ===== toggle =====
static void toggle(const char* label, bool* v, const char* desc, std::function<void()> advanced = nullptr) {
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(10,10));
    ImGui::BeginChild(label, ImVec2(ImGui::GetContentRegionAvail().x - 10, 0), false, ImGuiWindowFlags_AlwaysUseWindowPadding);
    {
        ImRect wr = ImGui::GetCurrentWindow()->Rect();
        ImGui::GetWindowDrawList()->AddRect(wr.Min, wr.Max, ImColor(41,43,55, (int)(ImGui::GetStyle().Alpha*255)), 8, 0, 1);
        ImGui::SetCursorPos(ImVec2(10,10));
        internal_toggle(label, v);
        ImGui::SetCursorPosX(10);
        if (desc) {
            ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(155/255.f,155/255.f,155/255.f,1));
            ImGui::TextWrapped("%s", desc);
            ImGui::PopStyleColor();
        }
        if (advanced) {
            ImGui::SetCursorPosX(0);
            ImVec2 lp = ImGui::GetCursorScreenPos();
            ImGui::GetWindowDrawList()->AddLine(lp, ImVec2(lp.x+ImGui::GetWindowSize().x, lp.y), ImColor(41,43,55,(int)(ImGui::GetStyle().Alpha*255)));
            ImGui::Dummy(ImVec2(0,0));
            ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(0,0));
            ImGui::BeginChild((std::string(label)+"##2").c_str(), ImVec2(ImGui::GetContentRegionAvail().x,0), false, ImGuiWindowFlags_AlwaysUseWindowPadding);
            { advanced(); ImGui::EndChild(); }
            ImGui::PopStyleVar();
        }
        ImGui::EndChild();
    }
    ImGui::PopStyleVar();
}

// ===== slider_int =====
static bool slider_int(const char* label, int* v, int vmin, int vmax) {
    ImGuiWindow* w = ImGui::GetCurrentWindow();
    if (w->SkipItems) return false;
    const ImGuiStyle& st = ImGui::GetStyle();
    const ImGuiID id = w->GetID(label);
    const float width = ImGui::GetContentRegionAvail().x;
    const ImVec2 ls = ImGui::CalcTextSize(label, NULL, true);
    const ImVec2 pos = w->DC.CursorPos;
    const float track_h = 5.0f;
    const float gap     = 6.0f;
    const ImRect label_bb(pos, ImVec2(pos.x + width, pos.y + ls.y));
    const ImRect track_bb(ImVec2(pos.x, label_bb.Max.y + gap), ImVec2(pos.x + width, label_bb.Max.y + gap + track_h));
    const ImRect hit_bb(ImVec2(track_bb.Min.x, track_bb.Min.y - 7), ImVec2(track_bb.Max.x, track_bb.Max.y + 7));
    const ImRect total_bb(pos, track_bb.Max);
    ImGui::ItemSize(total_bb, st.FramePadding.y);
    if (!ImGui::ItemAdd(total_bb, id)) return false;
    bool hovered, held;
    bool pressed = ImGui::ButtonBehavior(hit_bb, id, &hovered, &held);
    bool changed = false;
    if (held || pressed) {
        float ratio = ImClamp((ImGui::GetIO().MousePos.x - track_bb.Min.x) / track_bb.GetWidth(), 0.f, 1.f);
        int nv = vmin + (int)roundf(ratio * (vmax - vmin));
        if (nv != *v) { *v = nv; changed = true; }
    }
    ImDrawList* d = w->DrawList;
    ImVec4 text = anim_v(id+6, (held||hovered||changed) ? ImVec4(1,1,1,1) : ImVec4(155/255.f,155/255.f,155/255.f,1));
    char vb[64]; snprintf(vb, sizeof(vb), "%d", *v);
    ImVec2 sep = ImGui::CalcTextSize(">>");
    d->AddText(label_bb.Min, ImGui::ColorConvertFloat4ToU32(text), label);
    d->AddText(ImVec2(label_bb.Min.x + ls.x + 5, label_bb.Min.y), ImColor(65,65,65), ">>");
    d->AddText(ImVec2(label_bb.Min.x + ls.x + 5 + sep.x + 5, label_bb.Min.y), ImColor(155,155,155), vb);
    const float r = track_h * 0.5f;
    d->AddRectFilled(track_bb.Min, track_bb.Max, ImColor(55,55,66,(int)(st.Alpha*255)), r);
    float ratio = (float)(*v - vmin) / (float)(vmax - vmin);
    if (ratio > 0.001f) {
        ImVec2 fill_max(track_bb.Min.x + track_bb.GetWidth() * ratio, track_bb.Max.y);
        int vs = d->VtxBuffer.Size;
        d->AddRectFilled(track_bb.Min, fill_max, ImColor(25,25,25,(int)(st.Alpha*255)), r);
        int ve = d->VtxBuffer.Size;
        if (ve > vs) ImGui::ShadeVertsLinearColorGradientKeepAlpha(d, vs, ve, track_bb.Min, fill_max, IM_COL32(218,221,216,255), IM_COL32(234,193,251,255));
    }
    return changed;
}

// ===== colorpicker =====
static void color(const char* label, std::vector<ImVec4*> colors) {
    ImGuiWindow* w = ImGui::GetCurrentWindow();
    if (w->SkipItems) return;
    const ImGuiStyle& st = ImGui::GetStyle();
    const ImGuiID id = w->GetID(label);
    const ImVec2 ls = ImGui::CalcTextSize(label, NULL, true);
    const float sq = ImGui::GetFrameHeight();
    const float width = ImGui::GetContentRegionAvail().x;
    const ImVec2 pos = w->DC.CursorPos;
    const ImRect total_bb(pos, pos + ImVec2(width, ls.y + st.FramePadding.y*2));
    ImGui::ItemSize(total_bb, st.FramePadding.y);
    if (!ImGui::ItemAdd(total_bb, id)) return;
    ImDrawList* d = w->DrawList;
    ImVec2 min = total_bb.Max - ImVec2(0, sq-2);
    for (int i=0;i<(int)colors.size();i++){
        ImRect cb(ImVec2(min.x - sq*(i+1) - 8*i, min.y), ImVec2(min.x - sq*i - 8*i, total_bb.Max.y-2));
        ImGuiID cid = id*10*(i+1);
        ImGui::ItemAdd(cb, cid);
        bool h2,hd; bool p2 = ImGui::ButtonBehavior(cb, cid, &h2, &hd);
        char pn[48]; snprintf(pn, sizeof(pn), "##col_pop_%d_%d", (int)(id % 100000), i);
        if (p2) ImGui::OpenPopup(pn);
        d->AddRectFilled(cb.Min, cb.Max, ImGui::ColorConvertFloat4ToU32(*colors[i]), 3);
        d->AddRect(cb.Min, cb.Max, ImColor(55,55,66,(int)(st.Alpha*255)), 3);
    }
    if (ls.x>0) d->AddText(total_bb.Min, ImColor(155,155,155), label);
    for (int i=0;i<(int)colors.size();i++){
        char pn[48]; snprintf(pn, sizeof(pn), "##col_pop_%d_%d", (int)(id % 100000), i);
        if (ImGui::BeginPopup(pn)) {
            float a = anim_f(id+7+i,1.f,0.08f);
            ImGui::PushStyleVar(ImGuiStyleVar_Alpha, a*st.Alpha);
            ImGui::PushStyleColor(ImGuiCol_WindowBg, ImVec4(10/255.f,14/255.f,21/255.f,a*st.Alpha));
            ImGui::PushStyleColor(ImGuiCol_Border, ImVec4(25/255.f,32/255.f,40/255.f,a*st.Alpha));
            ImGui::ColorPicker4("##p",(float*)colors[i], ImGuiColorEditFlags_NoInputs|ImGuiColorEditFlags_NoSidePreview|ImGuiColorEditFlags_AlphaBar);
            ImGui::PopStyleColor(2); ImGui::PopStyleVar();
            ImGui::EndPopup();
        } else anim_f(id+7+i,0.f,0.08f);
    }
}

// ===== simple_category =====
static void begin_category(const char* label){
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(10,10));
    ImGui::BeginChild(label, ImVec2(ImGui::GetContentRegionAvail().x-10,0), false, ImGuiWindowFlags_AlwaysUseWindowPadding);
    {
        ImRect wr = ImGui::GetCurrentWindow()->Rect();
        ImGui::GetWindowDrawList()->AddRect(wr.Min, wr.Max, ImColor(41,43,55,(int)(ImGui::GetStyle().Alpha*255)), 8, 0, 1);
        ImGui::Text("%s", label);
        ImGui::SetCursorPosX(0);
        ImVec2 lp = ImGui::GetCursorScreenPos();
        ImGui::GetWindowDrawList()->AddLine(lp, ImVec2(lp.x+ImGui::GetWindowSize().x, lp.y), ImColor(41,43,55,(int)(ImGui::GetStyle().Alpha*255)));
        ImGui::Dummy(ImVec2(0,0));
        ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(0,0));
        ImGui::BeginChild((std::string(label)+"##2").c_str(), ImVec2(ImGui::GetContentRegionAvail().x,0), false, ImGuiWindowFlags_AlwaysUseWindowPadding);
    }
}
static void end_category(){ ImGui::EndChild(); ImGui::PopStyleVar(); ImGui::EndChild(); ImGui::PopStyleVar(); }

#pragma mark - Metal Host View
@interface UIOverlayHostView : UIView
@end
@implementation UIOverlayHostView
+ (Class)layerClass { return [CAMetalLayer class]; }
- (void)touchesBegan:(NSSet<UITouch*>*)t withEvent:(UIEvent*)e {
    UITouch* touch=[t anyObject];
    g_touchScreenPos=[touch locationInView:nil];
    CGPoint p=[touch locationInView:self];
    ImGui::GetIO().MousePos=ImVec2(p.x,p.y); ImGui::GetIO().MouseDown[0]=true;
}
- (void)touchesMoved:(NSSet<UITouch*>*)t withEvent:(UIEvent*)e {
    UITouch* touch=[t anyObject];
    g_touchScreenPos=[touch locationInView:nil];
    CGPoint p=[touch locationInView:self];
    ImGui::GetIO().MousePos=ImVec2(p.x,p.y);
}
- (void)touchesEnded:(NSSet<UITouch*>*)t withEvent:(UIEvent*)e { ImGui::GetIO().MouseDown[0]=false; }
- (void)touchesCancelled:(NSSet<UITouch*>*)t withEvent:(UIEvent*)e { ImGui::GetIO().MouseDown[0]=false; }
@end

#pragma mark - Manager
@interface AntisocialGUIManager : NSObject
@property (nonatomic, strong) UIView *floatingIcon;
@property (nonatomic, strong) UIOverlayHostView *hostView;
@property (nonatomic, strong) CAMetalLayer *metalLayer;
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLCommandQueue> commandQueue;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) BOOL isReady, isMenuVisible, isDragging;
@property (nonatomic, assign) int m_current, m_sub;
@property (nonatomic, assign) CGPoint menuOffset, dragStartPos;
@property (nonatomic, assign) CGFloat screenWidth, screenHeight;
@end
@implementation AntisocialGUIManager
static AntisocialGUIManager* sharedInst=nil;
+ (AntisocialGUIManager*)shared { if(!sharedInst) sharedInst=[[self alloc] init]; return sharedInst; }
+ (void)load { for(int i=1;i<=15;i++) dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(i*NSEC_PER_SEC)),dispatch_get_main_queue(),^{ [[AntisocialGUIManager shared] trySetup]; }); }
- (UIWindow*)findKeyWindow { for(UIScene* s in UIApplication.sharedApplication.connectedScenes){ if(![s isKindOfClass:[UIWindowScene class]])continue; for(UIWindow* w in ((UIWindowScene*)s).windows) if(w.isKeyWindow) return w;} return nil; }

- (void)setupFloatingIcon:(UIWindow*)kw {
    CGSize sc = kw.bounds.size;
    CGFloat size = 42.0f;
    CGFloat ix = sc.width - 66, iy = 42;
    self.floatingIcon = [[UIView alloc] initWithFrame:CGRectMake(ix, iy, size, size)];
    self.floatingIcon.backgroundColor = [UIColor colorWithRed:10/255.f green:10/255.f blue:18/255.f alpha:0.95];
    self.floatingIcon.layer.cornerRadius = size * 0.5f;
    self.floatingIcon.layer.borderWidth = 1.0f;
    self.floatingIcon.layer.borderColor = [UIColor colorWithRed:180/255.f green:130/255.f blue:255/255.f alpha:0.6].CGColor;
    self.floatingIcon.layer.masksToBounds = NO;
    self.floatingIcon.layer.shadowColor = [UIColor colorWithRed:180/255.f green:100/255.f blue:255/255.f alpha:1.0].CGColor;
    self.floatingIcon.layer.shadowOffset = CGSizeZero;
    self.floatingIcon.layer.shadowRadius = 12.0f;
    self.floatingIcon.layer.shadowOpacity = 0.9f;
    CAShapeLayer *logoShape = [CAShapeLayer layer];
    UIBezierPath *path = [UIBezierPath bezierPath];
    float s = size / 50.0f;
    [path moveToPoint:CGPointMake(25*s, 13*s)];
    [path addLineToPoint:CGPointMake(14*s, 36*s)];
    [path addLineToPoint:CGPointMake(19*s, 36*s)];
    [path addLineToPoint:CGPointMake(25*s, 22*s)];
    [path addLineToPoint:CGPointMake(31*s, 36*s)];
    [path addLineToPoint:CGPointMake(36*s, 36*s)];
    [path closePath];
    [path moveToPoint:CGPointMake(20*s, 29*s)];
    [path addLineToPoint:CGPointMake(30*s, 29*s)];
    [path addLineToPoint:CGPointMake(30*s, 32*s)];
    [path addLineToPoint:CGPointMake(20*s, 32*s)];
    [path closePath];
    logoShape.path = path.CGPath;
    logoShape.fillColor = [UIColor whiteColor].CGColor;
    logoShape.frame = CGRectMake(0,0,size,size);
    CAGradientLayer *grad = [CAGradientLayer layer];
    grad.frame = CGRectMake(0,0,size,size);
    grad.colors = @[
        (id)[UIColor colorWithRed:238/255.f green:238/255.f blue:244/255.f alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:234/255.f green:193/255.f blue:251/255.f alpha:1.0].CGColor
    ];
    grad.startPoint = CGPointMake(0,0);
    grad.endPoint = CGPointMake(1,1);
    grad.mask = logoShape;
    [self.floatingIcon.layer addSublayer:grad];
    CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
    pulse.fromValue = @(0.45f); pulse.toValue = @(1.0f);
    pulse.duration = 1.6f; pulse.autoreverses = YES; pulse.repeatCount = HUGE_VALF;
    pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.floatingIcon.layer addAnimation:pulse forKey:@"neonPulse"];
    CABasicAnimation *pulseR = [CABasicAnimation animationWithKeyPath:@"shadowRadius"];
    pulseR.fromValue = @(8.0f); pulseR.toValue = @(18.0f);
    pulseR.duration = 1.6f; pulseR.autoreverses = YES; pulseR.repeatCount = HUGE_VALF;
    pulseR.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.floatingIcon.layer addAnimation:pulseR forKey:@"neonPulseR"];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleMenu)];
    [self.floatingIcon addGestureRecognizer:tap];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleIconPan:)];
    [self.floatingIcon addGestureRecognizer:pan];
    [kw addSubview:self.floatingIcon];
}

- (void)handleIconPan:(UIPanGestureRecognizer*)pan {
    CGPoint translation = [pan translationInView:pan.view.superview];
    CGPoint newCenter = CGPointMake(pan.view.center.x + translation.x, pan.view.center.y + translation.y);
    CGSize sc = [UIScreen mainScreen].bounds.size;
    newCenter.x = MAX(21, MIN(sc.width-21, newCenter.x));
    newCenter.y = MAX(21, MIN(sc.height-21, newCenter.y));
    pan.view.center = newCenter;
    [pan setTranslation:CGPointZero inView:pan.view.superview];
}

- (void)trySetup {
    if(self.hostView) return; UIWindow* kw=[self findKeyWindow]; if(!kw) return;
    CGFloat scale=[UIScreen mainScreen].scale; CGSize sc=kw.bounds.size;
    self.screenWidth=sc.width; self.screenHeight=sc.height;
    CGFloat W=620,H=370, px=(sc.width-W)*0.5, py=(sc.height-H)*0.5;
    self.menuOffset=CGPointMake(px,py);
    self.hostView=[[UIOverlayHostView alloc] initWithFrame:CGRectMake(px,py,W,H)];
    self.hostView.backgroundColor=[UIColor clearColor]; self.hostView.hidden=YES; self.hostView.userInteractionEnabled=NO;
    [kw addSubview:self.hostView];
    self.device=MTLCreateSystemDefaultDevice(); self.commandQueue=[self.device newCommandQueue];
    self.metalLayer=(CAMetalLayer*)self.hostView.layer;
    self.metalLayer.device=self.device; self.metalLayer.pixelFormat=MTLPixelFormatBGRA8Unorm;
    self.metalLayer.framebufferOnly=NO; self.metalLayer.opaque=NO;
    self.metalLayer.backgroundColor=[UIColor clearColor].CGColor; self.metalLayer.contentsScale=scale;
    self.metalLayer.drawableSize=CGSizeMake(W*scale,H*scale);
    ImGui::CreateContext(); ImGuiIO& io=ImGui::GetIO();
    io.DisplaySize=ImVec2(W,H); io.DisplayFramebufferScale=ImVec2(scale,scale);
    io.ConfigFlags|=ImGuiConfigFlags_NoMouseCursorChange;
    io.Fonts->TexGlyphPadding=1;
    ImFontConfig mc; mc.FontDataOwnedByAtlas=false;
    io.Fonts->AddFontFromMemoryTTF((void*)font_medium,sizeof(font_medium),14.f*scale,&mc,io.Fonts->GetGlyphRangesCyrillic());
    ImFontConfig lc; lc.FontDataOwnedByAtlas=false;
    logo_font=io.Fonts->AddFontFromMemoryTTF((void*)logo_ttf,sizeof(logo_ttf),48.f*scale,&lc);
    io.FontGlobalScale=1.0f/scale;
    ImGui::GetStyle().WindowRounding=12.f;
    ImGui::GetStyle().Colors[ImGuiCol_Border]=ImColor(41,41,55).Value;
    ImGui::GetStyle().Colors[ImGuiCol_WindowBg]=ImColor(16,16,28).Value;
    ImGui::GetStyle().Colors[ImGuiCol_TextSelectedBg]=ImVec4(0,0,0,0);
    ImGui_ImplMetal_Init(self.device);
    self.m_current=0; self.m_sub=0; self.isReady=YES; self.isMenuVisible=NO;
    [self setupFloatingIcon:kw];
    self.displayLink=[CADisplayLink displayLinkWithTarget:self selector:@selector(render)];
    [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}
- (void)toggleMenu {
    self.isMenuVisible=!self.isMenuVisible;
    if(!self.isMenuVisible){ImGui::GetIO().MouseDown[0]=false;ImGui::GetIO().MousePos=ImVec2(-FLT_MAX,-FLT_MAX);}
}

- (void)render {
    if(!self.isReady) return;
    ImGuiIO& io=ImGui::GetIO();
    float dt = io.DeltaTime;

    // ===== АНИМАЦИЯ 1: ОТКРЫТИЕ/ЗАКРЫТИЕ ОКНА =====
    static float open_anim=0.f;
    float target_open = self.isMenuVisible ? 1.f : 0.f;
    open_anim += (target_open - open_anim) * ImClamp(dt/0.18f, 0.f, 1.f);
    if (open_anim < 0.001f) open_anim = 0.f;
    if (open_anim > 0.999f) open_anim = 1.f;

    bool should_show = self.isMenuVisible || open_anim > 0.005f;
    if (self.hostView.hidden == should_show) self.hostView.hidden = !should_show;
    self.hostView.userInteractionEnabled = self.isMenuVisible && open_anim > 0.95f;
    if (!should_show) return;

    // ===== АНИМАЦИЯ 2: ПЕРЕКЛЮЧЕНИЕ ВКЛАДОК =====
    static float content_anim=1.f;
    static int last_tab=-1, last_sub=-1;
    if (last_tab != self.m_current || last_sub != self.m_sub) content_anim = 0.f;
    last_tab=self.m_current; last_sub=self.m_sub;
    content_anim += (1.f - content_anim) * ImClamp(dt/0.18f, 0.f, 1.f);
    if (content_anim > 0.999f) content_anim = 1.f;

    id<CAMetalDrawable> dr=[self.metalLayer nextDrawable]; if(!dr) return;
    MTLRenderPassDescriptor* rp=[MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture=dr.texture; rp.colorAttachments[0].loadAction=MTLLoadActionClear;
    rp.colorAttachments[0].storeAction=MTLStoreActionStore;
    rp.colorAttachments[0].clearColor=MTLClearColorMake(16/255.f,16/255.f,28/255.f,1.0f);
    ImGui_ImplMetal_NewFrame(rp); ImGui::NewFrame();

    hooks::update();
    
    const float W=620,H=370,left=140,top=40;
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding,ImVec2(0,0));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowBorderSize,0);
    ImGui::SetNextWindowSize(ImVec2(W,H));
    ImGui::SetNextWindowPos(ImVec2(0,0), ImGuiCond_Always);
    ImGui::Begin("##main",0,ImGuiWindowFlags_NoDecoration|ImGuiWindowFlags_NoBackground|ImGuiWindowFlags_NoBringToFrontOnFocus);
    {
        // Анимация открытия/закрытия (всё окно)
        ImGui::PushStyleVar(ImGuiStyleVar_Alpha, open_anim);

        ImRect wr=ImGui::GetCurrentWindow()->Rect(); ImDrawList* dl=ImGui::GetWindowDrawList();
        int vs=dl->VtxBuffer.Size;
        dl->AddRectFilled(wr.Min,wr.Max,ImColor(16,16,28),ImGui::GetStyle().WindowRounding);
        int ve=dl->VtxBuffer.Size;
        ImGui::ShadeVertsLinearColorGradientKeepAlpha(dl,vs,ve,wr.Min,wr.Max+ImVec2(600,600),IM_COL32(16,16,28,255),IM_COL32(27,15,61,255));

        // ЛЕВЫЙ САЙДБАР
        ImGui::SetCursorPos(ImVec2(0,0));
        ImGui::BeginChild("##left",ImVec2(left,wr.GetHeight()),false);
        {
            if(logo_font){
                ImGui::PushFont(logo_font);
                ImVec2 gs=ImGui::CalcTextSize("A");
                ImGui::SetCursorPos(ImVec2(left/2-gs.x/2,20));
                ImVec2 fill_min=ImGui::GetCursorScreenPos();
                int v1=dl->VtxBuffer.Size;
                ImGui::Text("A");
                int v2=dl->VtxBuffer.Size;
                ImVec2 fill_max=fill_min+gs;
                ImGui::ShadeVertsLinearColorGradientKeepAlpha(dl,v1,v2,fill_min,fill_max,IM_COL32(218,221,216,255),IM_COL32(234,193,251,255));
                ImGui::PopFont();
            }
            ImGui::ItemSize(ImVec2(0,10));
            const char* tabs[]={"Visuals","Combat","World","Movement","Misc","Configs"};
            for(int it=0;it<6;it++){
                ImVec2 cc=ImGui::GetCursorScreenPos();
                ImVec2 ts=ImVec2(left,26);
                if(ImGui::InvisibleButton(tabs[it],ts)){ self.m_current=it; self.m_sub=0; }
                ImRect tr(cc+ImVec2(11,0), cc+ts-ImVec2(10,0));
                ImVec4 txt=anim_v(ImGui::GetID(tabs[it])+1, (it==self.m_current)?ImVec4(120/255.f,123/255.f,173/255.f,1):ImVec4(220/255.f,220/255.f,220/255.f,1));
                ImVec4 bgc=anim_v(ImGui::GetID(tabs[it])+2, (it==self.m_current)?ImVec4(26/255.f,27/255.f,47/255.f,1):ImVec4(26/255.f,27/255.f,47/255.f,0));
                ImVec4 outl=anim_v(ImGui::GetID(tabs[it])+3, (it==self.m_current)?ImVec4(1,1,1,8/255.f):ImVec4(1,1,1,0));
                int s1=dl->VtxBuffer.Size;
                dl->AddRectFilled(tr.Min,tr.Max,ImGui::ColorConvertFloat4ToU32(bgc),6);
                int s2=dl->VtxBuffer.Size;
                if(s2>s1) ImGui::ShadeVertsLinearColorGradientKeepAlpha(dl,s1,s2,tr.Min,tr.Max,IM_COL32(15,16,34,255),IM_COL32(26,27,47,255));
                dl->AddRect(tr.Min,tr.Max,ImGui::ColorConvertFloat4ToU32(outl),6,0,1);
                ImVec2 tsz=ImGui::CalcTextSize(tabs[it]);
                float pd=tr.GetHeight()/2-tsz.y/2;
                dl->AddText(tr.Min+ImVec2(pd*2,pd),ImGui::ColorConvertFloat4ToU32(txt),tabs[it]);
            }
            ImRect child_wr=ImGui::GetCurrentWindow()->Rect();
            ImRect pr=ImRect(ImVec2(child_wr.Min.x+11,child_wr.Max.y-10-38), child_wr.Max-ImVec2(10,10));
            dl->AddRectFilled(pr.Min,pr.Max,ImColor(255,255,255,7),8);
            dl->AddRect(pr.Min,pr.Max,ImColor(27,29,42),8);
            float rad=pr.GetHeight()/2-6;
            dl->AddCircle(ImVec2(pr.Min.x+rad+6,pr.GetCenter().y),rad,ImColor(255,255,255),64);
            dl->AddText(ImVec2(pr.Min.x+rad*2+12,pr.GetCenter().y-ImGui::CalcTextSize("@STANDLEO").y+1),ImColor(255,255,255),"@STANDLEO");
            dl->AddText(ImVec2(pr.Min.x+rad*2+12,pr.GetCenter().y-1),ImColor(245,215,66),"Premium");
            ImGui::EndChild();
        }

        // ВЕРХНИЕ SUBTABS
        ImGui::SetCursorPos(ImVec2(left,0));
        ImGui::BeginChild("##top",ImVec2(ImGui::GetContentRegionAvail().x,top),false);
        {
            ImGui::SetCursorPosX(ImGui::GetCursorPosX()+5);
            const char* sub[]={"General","Advanced"};
            for(int it=0;it<2;it++){
                ImVec2 cc=ImGui::GetCursorScreenPos();
                ImVec2 ts=ImVec2(ImGui::CalcTextSize(sub[it]).x+20,top);
                if(ImGui::InvisibleButton(sub[it],ts)){ self.m_sub=it; }
                ImRect tr(cc+ImVec2(0,6),cc+ts-ImVec2(0,5));
                ImVec4 txt=anim_v(ImGui::GetID(sub[it]), (it==self.m_sub)?ImVec4(120/255.f,123/255.f,173/255.f,1):ImVec4(220/255.f,220/255.f,220/255.f,1));
                ImVec2 tsz=ImGui::CalcTextSize(sub[it]);
                dl->AddText(tr.GetCenter()-tsz/2,ImGui::ColorConvertFloat4ToU32(txt),sub[it]);
                ImGui::SameLine(0,0);
            }
            ImGui::EndChild();
        }

        // разделители
        dl->AddLine(ImVec2(wr.Min.x+left,wr.Min.y+top),ImVec2(wr.Max.x,wr.Min.y+top),ImColor(41,43,55,80),1);
        dl->AddLine(ImVec2(wr.Min.x+left,wr.Min.y+top),ImVec2(wr.Min.x+left,wr.Max.y),ImColor(25,25,35,40),1);

        // ===== КОНТЕНТ с анимацией переключения вкладок =====
        ImGui::PushStyleVar(ImGuiStyleVar_Alpha, content_anim);
        ImGui::SetCursorPos(ImVec2(left+11, top+10 + (25.0f*(1.0f-content_anim))));
        float availW = W - left - 22;
        float colw = (availW - 10) * 0.5f;
        float colh = H - top - 20;
        ImGui::PushStyleVar(ImGuiStyleVar_ItemSpacing,ImVec2(10,10));

        ImGui::BeginChild("##c1",ImVec2(colw,colh),false,ImGuiWindowFlags_NoScrollbar);
        {
            if(self.m_sub==0){
                if(self.m_current==0){
                    toggle("Box ESP",&g_esp_box,"With configuration!",[]{ internal_toggle("Internal too?",&g_internal); slider_int("And slider??",&g_slider,-5,5); color("Colorpicker",{&g_col1,&g_col2}); });
                    toggle("Health Bar",&g_esp_health,nullptr);
                    toggle("Nickname",&g_esp_nickname,nullptr);
                } else if(self.m_current==1){
                    begin_category("Aim"); internal_toggle("Wallbang",&g_wallbang); internal_toggle("NoRecoil",&g_norecoil); end_category();
                } else if(self.m_current==2){
                    begin_category("ESP Settings");
                    slider_int("ESP Distance",&g_esp_dist,50,300);
                    color("ESP Color",{&g_col1,&g_col2});
                    end_category();
                } else if(self.m_current==3){
                    begin_category("Jump");
                    internal_toggle("BunnyHop", &g_bunnyhop);
                    if (g_bunnyhop) {
                        slider_int("BHop Speed", &g_bhop_speed, 100, 300);
                        }
                    end_category();
                } else if(self.m_current==4){
                    begin_category("Misc"); internal_toggle("Offscreen",&g_offscreen); internal_toggle("Fast Drop",&g_fast_drop); end_category();
                } else {
                    begin_category("Configs"); ImGui::TextColored(ImVec4(0.5f,0.5f,0.58f,1),"No configs yet"); end_category();
                }
            } else {
                if(self.m_current==0){
                    begin_category("Render"); slider_int("Max Distance",&g_slider2,0,500); end_category();
                } else if(self.m_current==1){
                    begin_category("Advanced"); slider_int("Recoil Mult",&g_slider,0,100); end_category();
                } else if(self.m_current==2){
                    begin_category("Advanced ESP"); slider_int("Line Width",&g_slider,1,10); end_category();
                } else if(self.m_current==3){
                    begin_category("Bhop Settings"); slider_int("Bhop Delay",&g_slider,0,50); end_category();
                } else if(self.m_current==4){
                    begin_category("Advanced Misc"); slider_int("Drop Speed",&g_slider,0,100); end_category();
                } else {
                    begin_category("Advanced"); ImGui::TextColored(ImVec4(0.5f,0.5f,0.58f,1),"Empty"); end_category();
                }
            }
            ImGui::EndChild();
        }
        ImGui::SameLine(0,10);
        ImGui::BeginChild("##c2",ImVec2(colw,colh),false,ImGuiWindowFlags_NoScrollbar);
        {
            if(self.m_sub==0){
                if(self.m_current==0){
                    begin_category("Category example"); internal_toggle("Simple switch",&g_simple_switch); end_category();
                } else if(self.m_current==1){
                    begin_category("Status"); internal_toggle("Wallbang ON",&g_wallbang); internal_toggle("NoRecoil ON",&g_norecoil); end_category();
                } else if(self.m_current==2){
                    begin_category("ESP Options"); internal_toggle("Show Health",&g_esp_health); internal_toggle("Show Names",&g_esp_nickname); end_category();
                } else if(self.m_current==3){
                    begin_category("Strafe"); internal_toggle("Auto Strafe",&g_auto_strafe); end_category();
                } else if(self.m_current==4){
                 begin_category("Debug");
                 ImGui::TextColored(hooks::g_ready?ImVec4(0,1,0,1):ImVec4(1,0,0,1), "Base: 0x%lx", (unsigned long)hooks::g_base);
                 ImGui::TextColored(hooks::il2cpp_api_loaded?ImVec4(0,1,0,1):ImVec4(1,0,0,1), 
                                    "il2cpp API: %s", hooks::il2cpp_api_loaded?"LOADED":"NOT FOUND");
                 ImGui::Text("API resolved: %d/3", hooks::api_resolved);
                 ImGui::TextColored(hooks::rva_used?ImVec4(1,1,0,1):ImVec4(0,1,0,1),
                                    "RVA fallback: %s", hooks::rva_used?"ACTIVE":"not needed");
                 ImGui::Separator();
                 ImGui::Text("SetInputs: 0x%lx %s", (unsigned long)hooks::ptr_set_inputs, hooks::ptr_set_inputs?"OK":"FAIL");
                 ImGui::Text("get_Instance: 0x%lx %s", (unsigned long)hooks::ptr_get_inst, hooks::ptr_get_inst?"OK":"FAIL");
                 ImGui::Text("get_Weapon: 0x%lx %s", (unsigned long)hooks::ptr_get_weapon, hooks::ptr_get_weapon?"OK":"FAIL");
                 ImGui::Separator();
                 ImGui::Text("Player: 0x%lx", (unsigned long)hooks::c_player);
                 ImGui::Text("Weaponry: 0x%lx", (unsigned long)hooks::c_weap);
                 ImGui::Text("Gun: 0x%lx", (unsigned long)hooks::c_gun);
                 ImGui::Separator();
                 ImGui::TextColored(hooks::hook_calls>0?ImVec4(0,1,0,1):ImVec4(1,0,0,1), 
                                    "Hook calls: %d %s", hooks::hook_calls, hooks::hook_calls>0?"WORKING":"DEAD");
                 ImGui::Text("Chain OK: %d | Fail: %d", hooks::chain_ok, hooks::chain_fail);
                 ImGui::TextColored(hooks::c_gun?ImVec4(0,1,0,1):ImVec4(1,0,0,1), 
                                    "Gun target: %s", hooks::c_gun?"FOUND":"NULL");
                 end_category();
                }
                } else {
                if(self.m_current==0){
                    begin_category("Visuals Adv"); internal_toggle("Outline",&g_esp_box); end_category();
                } else if(self.m_current==1){
                    begin_category("Aim");
                    internal_toggle("Wallbang", &g_wallbang);
                    internal_toggle("NoRecoil", &g_norecoil);
                    internal_toggle("Fast Fire", &g_fast_fire);
                    end_category();
                } else if(self.m_current==2){
                    begin_category("ESP Adv"); internal_toggle("Chams",&g_esp_health); end_category();
                } else if(self.m_current==3){
                    begin_category("Move Adv"); internal_toggle("No Slide",&g_auto_strafe); end_category();
                } else if(self.m_current==4){
                    begin_category("Misc Adv"); internal_toggle("No Flash",&g_fast_drop); end_category();
                } else {
                    begin_category("Adv"); ImGui::TextColored(ImVec4(0.5f,0.5f,0.58f,1),"Empty"); end_category();
                }
            }
            ImGui::EndChild();
        }
        ImGui::PopStyleVar();   // content_anim
        ImGui::PopStyleVar();   // ItemSpacing

        // drag
        ImVec2 mp=io.MousePos;
        bool inBar=(mp.x>=left&&mp.x<=W&&mp.y>=0&&mp.y<=top);
        if(inBar&&ImGui::IsMouseClicked(0)){
            self.isDragging=YES;
            self.dragStartPos=CGPointMake(g_touchScreenPos.x-self.menuOffset.x, g_touchScreenPos.y-self.menuOffset.y);
        }
        if(self.isDragging&&ImGui::IsMouseDown(0)){
            CGPoint target=CGPointMake(g_touchScreenPos.x-self.dragStartPos.x, g_touchScreenPos.y-self.dragStartPos.y);
            target.x=MAX(0,MIN(target.x,self.screenWidth-W));
            target.y=MAX(0,MIN(target.y,self.screenHeight-H));
            self.menuOffset=CGPointMake(self.menuOffset.x+(target.x-self.menuOffset.x)*0.25,
                                        self.menuOffset.y+(target.y-self.menuOffset.y)*0.25);
            self.hostView.frame=CGRectMake(self.menuOffset.x,self.menuOffset.y,W,H);
        } else if(!ImGui::IsMouseDown(0)) self.isDragging=NO;

        ImGui::PopStyleVar();   // open_anim
        ImGui::End();
    }
    ImGui::PopStyleVar(2);

    ImGui::Render();
    id<MTLCommandBuffer> cb=[self.commandQueue commandBuffer];
    id<MTLRenderCommandEncoder> en=[cb renderCommandEncoderWithDescriptor:rp];
    ImGui_ImplMetal_RenderDrawData(ImGui::GetDrawData(),cb,en);
    [en endEncoding];[cb presentDrawable:dr];[cb commit];
}
@end
