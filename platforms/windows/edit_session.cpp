// Liana Windows TSF 编辑会话实现
#include "edit_session.h"
#include "guids.h"

#include <oleauto.h>
#include <new>

namespace liana {

std::wstring Utf8ToUtf16(const std::string& utf8) {
    if (utf8.empty()) return {};
    const int n = MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
    if (n <= 0) return {};
    std::wstring out(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), &out[0], n);
    return out;
}

std::string Utf16ToUtf8(const std::wstring& utf16) {
    if (utf16.empty()) return {};
    const int n = WideCharToMultiByte(CP_UTF8, 0, utf16.data(), static_cast<int>(utf16.size()),
                                      nullptr, 0, nullptr, nullptr);
    if (n <= 0) return {};
    std::string out(static_cast<size_t>(n), '\0');
    WideCharToMultiByte(CP_UTF8, 0, utf16.data(), static_cast<int>(utf16.size()),
                        &out[0], n, nullptr, nullptr);
    return out;
}

// ---- CLianaEditSession ----

CLianaEditSession::CLianaEditSession(ITfContext* context,
                                     EditOp op,
                                     std::wstring text,
                                     EditSessionCallbacks cb)
    : context_(context), op_(op), text_(std::move(text)), cb_(cb) {
    if (context_) context_->AddRef();
}

CLianaEditSession::~CLianaEditSession() {
    if (context_) context_->Release();
}

STDMETHODIMP CLianaEditSession::QueryInterface(REFIID riid, void** ppv) {
    if (!ppv) return E_INVALIDARG;
    *ppv = nullptr;
    if (riid == IID_IUnknown || riid == IID_ITfEditSession) {
        *ppv = static_cast<ITfEditSession*>(this);
        AddRef();
        return S_OK;
    }
    return E_NOINTERFACE;
}

STDMETHODIMP_(ULONG) CLianaEditSession::AddRef() {
    return static_cast<ULONG>(InterlockedIncrement(&ref_));
}

STDMETHODIMP_(ULONG) CLianaEditSession::Release() {
    const ULONG c = static_cast<ULONG>(InterlockedDecrement(&ref_));
    if (c == 0) delete this;
    return c;
}

void CLianaEditSession::ApplyDisplayAttribute(TfEditCookie ec, ITfRange* range) {
    if (!context_ || !range || cb_.display_attr_atom == TF_INVALID_GUIDATOM) return;
    ITfProperty* prop = nullptr;
    if (SUCCEEDED(context_->GetProperty(GUID_LianaPropAttribute, &prop)) && prop) {
        VARIANT var;
        VariantInit(&var);
        var.vt = VT_I4;
        var.lVal = static_cast<LONG>(cb_.display_attr_atom);
        prop->SetValue(ec, range, &var);
        prop->Release();
    }
}

void CLianaEditSession::ClearDisplayAttribute(TfEditCookie ec, ITfRange* range) {
    if (!context_ || !range) return;
    ITfProperty* prop = nullptr;
    if (SUCCEEDED(context_->GetProperty(GUID_LianaPropAttribute, &prop)) && prop) {
        prop->Clear(ec, range);
        prop->Release();
    }
}

bool CLianaEditSession::CaptureCaretRect(TfEditCookie ec, ITfRange* range) {
    if (!context_ || !range || !cb_.out_caret_rect || !cb_.out_has_caret_rect) return false;
    ITfContextView* view = nullptr;
    if (SUCCEEDED(context_->GetActiveView(&view)) && view) {
        RECT rc{};
        BOOL clipped = FALSE;
        if (SUCCEEDED(view->GetTextExt(ec, range, &rc, &clipped))) {
            if (rc.left != 0 || rc.top != 0 || rc.right != 0 || rc.bottom != 0) {
                *cb_.out_caret_rect = rc;
                *cb_.out_has_caret_rect = true;
                view->Release();
                return true;
            }
        }
        view->Release();
    }
    return false;
}

HRESULT CLianaEditSession::StartCompositionIfNeeded(TfEditCookie ec) {
    if (!cb_.composition_slot) return E_POINTER;
    if (*cb_.composition_slot) return S_OK;

    ITfInsertAtSelection* insert = nullptr;
    HRESULT hr = context_->QueryInterface(IID_ITfInsertAtSelection, reinterpret_cast<void**>(&insert));
    if (FAILED(hr) || !insert) return hr;

    ITfRange* range = nullptr;
    hr = insert->InsertTextAtSelection(ec, TF_IAS_QUERYONLY, nullptr, 0, &range);
    insert->Release();
    if (FAILED(hr) || !range) return hr;

    ITfContextComposition* ctx_comp = nullptr;
    hr = context_->QueryInterface(IID_ITfContextComposition, reinterpret_cast<void**>(&ctx_comp));
    if (SUCCEEDED(hr) && ctx_comp) {
        ITfComposition* comp = nullptr;
        hr = ctx_comp->StartComposition(ec, range, cb_.composition_sink, &comp);
        if (SUCCEEDED(hr) && comp) {
            *cb_.composition_slot = comp;
        }
        ctx_comp->Release();
    }
    range->Release();
    return hr;
}

void CLianaEditSession::EndCompositionInternal(TfEditCookie ec) {
    if (!cb_.composition_slot || !*cb_.composition_slot) return;
    ITfComposition* comp = *cb_.composition_slot;
    ITfRange* range = nullptr;
    if (SUCCEEDED(comp->GetRange(&range)) && range) {
        ClearDisplayAttribute(ec, range);
        // 把光标折叠到组合串末尾
        range->Collapse(ec, TF_ANCHOR_END);
        TF_SELECTION sel{};
        sel.range = range;
        sel.style.ase = TF_AE_NONE;
        sel.style.fInterimChar = FALSE;
        context_->SetSelection(ec, 1, &sel);
        CaptureCaretRect(ec, range);
        range->Release();
    }
    comp->EndComposition(ec);
    comp->Release();
    *cb_.composition_slot = nullptr;
}

STDMETHODIMP CLianaEditSession::DoEditSession(TfEditCookie ec) {
    if (!context_) return E_UNEXPECTED;

    switch (op_) {
        case EditOp::kUpdatePreedit: {
            if (FAILED(StartCompositionIfNeeded(ec))) return S_OK;
            ITfComposition* comp = *cb_.composition_slot;
            if (!comp) return S_OK;

            ITfRange* range = nullptr;
            if (SUCCEEDED(comp->GetRange(&range)) && range) {
                range->SetText(ec, 0, text_.c_str(), static_cast<LONG>(text_.size()));
                ApplyDisplayAttribute(ec, range);

                // 光标停在预编辑串末端；候选窗锚点取真实插入光标，而不是整段预编辑范围。
                ITfRange* caret_range = nullptr;
                bool captured = false;
                if (SUCCEEDED(range->Clone(&caret_range)) && caret_range) {
                    caret_range->Collapse(ec, TF_ANCHOR_END);
                    TF_SELECTION sel{};
                    sel.range = caret_range;
                    sel.style.ase = TF_AE_NONE;
                    sel.style.fInterimChar = FALSE;
                    context_->SetSelection(ec, 1, &sel);
                    captured = CaptureCaretRect(ec, caret_range);
                    caret_range->Release();
                }
                if (!captured) CaptureCaretRect(ec, range);
                range->Release();
            }
            return S_OK;
        }

        case EditOp::kCommitText: {
            if (cb_.composition_slot && *cb_.composition_slot) {
                ITfComposition* comp = *cb_.composition_slot;
                ITfRange* range = nullptr;
                if (SUCCEEDED(comp->GetRange(&range)) && range) {
                    ClearDisplayAttribute(ec, range);
                    range->SetText(ec, 0, text_.c_str(), static_cast<LONG>(text_.size()));
                    range->Release();
                }
                EndCompositionInternal(ec);
            } else if (!text_.empty()) {
                ITfInsertAtSelection* insert = nullptr;
                if (SUCCEEDED(context_->QueryInterface(IID_ITfInsertAtSelection,
                                                       reinterpret_cast<void**>(&insert))) && insert) {
                    ITfRange* range = nullptr;
                    if (SUCCEEDED(insert->InsertTextAtSelection(
                            ec, 0, text_.c_str(), static_cast<LONG>(text_.size()), &range)) && range) {
                        range->Collapse(ec, TF_ANCHOR_END);
                        TF_SELECTION sel{};
                        sel.range = range;
                        sel.style.ase = TF_AE_NONE;
                        sel.style.fInterimChar = FALSE;
                        context_->SetSelection(ec, 1, &sel);
                        CaptureCaretRect(ec, range);
                        range->Release();
                    }
                    insert->Release();
                }
            }
            return S_OK;
        }

        case EditOp::kCancelComposition: {
            if (cb_.composition_slot && *cb_.composition_slot) {
                ITfComposition* comp = *cb_.composition_slot;
                ITfRange* range = nullptr;
                if (SUCCEEDED(comp->GetRange(&range)) && range) {
                    ClearDisplayAttribute(ec, range);
                    range->SetText(ec, 0, L"", 0);
                    range->Release();
                }
                EndCompositionInternal(ec);
            }
            return S_OK;
        }

        case EditOp::kQueryCaretRect: {
            TF_SELECTION sel{};
            ULONG fetched = 0;
            if (SUCCEEDED(context_->GetSelection(ec, TF_DEFAULT_SELECTION, 1, &sel, &fetched)) &&
                fetched > 0 && sel.range) {
                ITfRange* caret_range = nullptr;
                bool captured = false;
                if (SUCCEEDED(sel.range->Clone(&caret_range)) && caret_range) {
                    caret_range->Collapse(ec, TF_ANCHOR_END);
                    captured = CaptureCaretRect(ec, caret_range);
                    caret_range->Release();
                }
                if (!captured) CaptureCaretRect(ec, sel.range);
                sel.range->Release();
            }
            return S_OK;
        }
    }

    return S_OK;
}

// ---- CLianaDisplayAttributeInfo ----

CLianaDisplayAttributeInfo::CLianaDisplayAttributeInfo() {
    Reset();
}

STDMETHODIMP CLianaDisplayAttributeInfo::QueryInterface(REFIID riid, void** ppv) {
    if (!ppv) return E_INVALIDARG;
    *ppv = nullptr;
    if (riid == IID_IUnknown || riid == IID_ITfDisplayAttributeInfo) {
        *ppv = static_cast<ITfDisplayAttributeInfo*>(this);
        AddRef();
        return S_OK;
    }
    return E_NOINTERFACE;
}

STDMETHODIMP_(ULONG) CLianaDisplayAttributeInfo::AddRef() {
    return static_cast<ULONG>(InterlockedIncrement(&ref_));
}

STDMETHODIMP_(ULONG) CLianaDisplayAttributeInfo::Release() {
    const ULONG c = static_cast<ULONG>(InterlockedDecrement(&ref_));
    if (c == 0) delete this;
    return c;
}

STDMETHODIMP CLianaDisplayAttributeInfo::GetGUID(GUID* pguid) {
    if (!pguid) return E_INVALIDARG;
    *pguid = GUID_LianaDisplayAttributeInput;
    return S_OK;
}

STDMETHODIMP CLianaDisplayAttributeInfo::GetDescription(BSTR* pbstrDesc) {
    if (!pbstrDesc) return E_INVALIDARG;
    *pbstrDesc = SysAllocString(L"Liana Preedit Input");
    return *pbstrDesc ? S_OK : E_OUTOFMEMORY;
}

STDMETHODIMP CLianaDisplayAttributeInfo::GetAttributeInfo(TF_DISPLAYATTRIBUTE* pda) {
    if (!pda) return E_INVALIDARG;
    *pda = attr_;
    return S_OK;
}

STDMETHODIMP CLianaDisplayAttributeInfo::SetAttributeInfo(const TF_DISPLAYATTRIBUTE* pda) {
    if (!pda) return E_INVALIDARG;
    attr_ = *pda;
    return S_OK;
}

STDMETHODIMP CLianaDisplayAttributeInfo::Reset() {
    attr_.crText.type = TF_CT_NONE;
    attr_.crBk.type = TF_CT_NONE;
    attr_.lsStyle = TF_LS_DOT;
    attr_.fBoldLine = FALSE;
    attr_.crLine.type = TF_CT_NONE;
    attr_.bAttr = TF_ATTR_INPUT;
    return S_OK;
}

// ---- CLianaEnumDisplayAttributeInfo ----

CLianaEnumDisplayAttributeInfo::CLianaEnumDisplayAttributeInfo() = default;

STDMETHODIMP CLianaEnumDisplayAttributeInfo::QueryInterface(REFIID riid, void** ppv) {
    if (!ppv) return E_INVALIDARG;
    *ppv = nullptr;
    if (riid == IID_IUnknown || riid == IID_IEnumTfDisplayAttributeInfo) {
        *ppv = static_cast<IEnumTfDisplayAttributeInfo*>(this);
        AddRef();
        return S_OK;
    }
    return E_NOINTERFACE;
}

STDMETHODIMP_(ULONG) CLianaEnumDisplayAttributeInfo::AddRef() {
    return static_cast<ULONG>(InterlockedIncrement(&ref_));
}

STDMETHODIMP_(ULONG) CLianaEnumDisplayAttributeInfo::Release() {
    const ULONG c = static_cast<ULONG>(InterlockedDecrement(&ref_));
    if (c == 0) delete this;
    return c;
}

STDMETHODIMP CLianaEnumDisplayAttributeInfo::Clone(IEnumTfDisplayAttributeInfo** ppEnum) {
    if (!ppEnum) return E_INVALIDARG;
    auto* clone = new (std::nothrow) CLianaEnumDisplayAttributeInfo();
    if (!clone) return E_OUTOFMEMORY;
    clone->index_ = index_;
    *ppEnum = clone;
    return S_OK;
}

STDMETHODIMP CLianaEnumDisplayAttributeInfo::Next(ULONG ulCount,
                                                  ITfDisplayAttributeInfo** rgInfo,
                                                  ULONG* pcFetched) {
    if (!rgInfo) return E_INVALIDARG;
    ULONG fetched = 0;
    if (ulCount > 0 && index_ == 0) {
        auto* info = new (std::nothrow) CLianaDisplayAttributeInfo();
        if (!info) return E_OUTOFMEMORY;
        rgInfo[0] = info;
        ++index_;
        fetched = 1;
    }
    if (pcFetched) *pcFetched = fetched;
    return fetched == ulCount ? S_OK : S_FALSE;
}

STDMETHODIMP CLianaEnumDisplayAttributeInfo::Reset() {
    index_ = 0;
    return S_OK;
}

STDMETHODIMP CLianaEnumDisplayAttributeInfo::Skip(ULONG ulCount) {
    if (ulCount > 0 && index_ == 0) {
        index_ = 1;
        return ulCount == 1 ? S_OK : S_FALSE;
    }
    return ulCount == 0 ? S_OK : S_FALSE;
}

}  // namespace liana
