// Liana Windows TSF 编辑会话与内联预编辑下划线属性
#ifndef LIANA_WINDOWS_EDIT_SESSION_H
#define LIANA_WINDOWS_EDIT_SESSION_H

#include <windows.h>
#include <msctf.h>
#include <string>

namespace liana {

std::wstring Utf8ToUtf16(const std::string& utf8);
std::string Utf16ToUtf8(const std::wstring& utf16);

enum class EditOp {
    kUpdatePreedit,
    kCommitText,
    kCancelComposition,
    kQueryCaretRect
};

struct EditSessionCallbacks {
    ITfComposition** composition_slot = nullptr;
    ITfCompositionSink* composition_sink = nullptr;
    TfGuidAtom display_attr_atom = TF_INVALID_GUIDATOM;
    RECT* out_caret_rect = nullptr;
    bool* out_has_caret_rect = nullptr;
};

class CLianaEditSession final : public ITfEditSession {
public:
    CLianaEditSession(ITfContext* context,
                      EditOp op,
                      std::wstring text,
                      EditSessionCallbacks cb);
    ~CLianaEditSession();

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override;
    STDMETHODIMP_(ULONG) AddRef() override;
    STDMETHODIMP_(ULONG) Release() override;

    // ITfEditSession
    STDMETHODIMP DoEditSession(TfEditCookie ec) override;

private:
    void ApplyDisplayAttribute(TfEditCookie ec, ITfRange* range);
    void ClearDisplayAttribute(TfEditCookie ec, ITfRange* range);
    void CaptureCaretRect(TfEditCookie ec, ITfRange* range);
    HRESULT StartCompositionIfNeeded(TfEditCookie ec);
    void EndCompositionInternal(TfEditCookie ec);

    LONG ref_ = 1;
    ITfContext* context_ = nullptr;
    EditOp op_ = EditOp::kQueryCaretRect;
    std::wstring text_;
    EditSessionCallbacks cb_;
};

// 内联拼音预编辑下划线样式（TF_LS_DOT）
class CLianaDisplayAttributeInfo final : public ITfDisplayAttributeInfo {
public:
    CLianaDisplayAttributeInfo();
    ~CLianaDisplayAttributeInfo() = default;

    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override;
    STDMETHODIMP_(ULONG) AddRef() override;
    STDMETHODIMP_(ULONG) Release() override;

    STDMETHODIMP GetGUID(GUID* pguid) override;
    STDMETHODIMP GetDescription(BSTR* pbstrDesc) override;
    STDMETHODIMP GetAttributeInfo(TF_DISPLAYATTRIBUTE* pda) override;
    STDMETHODIMP SetAttributeInfo(const TF_DISPLAYATTRIBUTE* pda) override;
    STDMETHODIMP Reset() override;

private:
    LONG ref_ = 1;
    TF_DISPLAYATTRIBUTE attr_{};
};

class CLianaEnumDisplayAttributeInfo final : public IEnumTfDisplayAttributeInfo {
public:
    CLianaEnumDisplayAttributeInfo();
    ~CLianaEnumDisplayAttributeInfo() = default;

    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override;
    STDMETHODIMP_(ULONG) AddRef() override;
    STDMETHODIMP_(ULONG) Release() override;

    STDMETHODIMP Clone(IEnumTfDisplayAttributeInfo** ppEnum) override;
    STDMETHODIMP Next(ULONG ulCount, ITfDisplayAttributeInfo** rgInfo, ULONG* pcFetched) override;
    STDMETHODIMP Reset() override;
    STDMETHODIMP Skip(ULONG ulCount) override;

private:
    LONG ref_ = 1;
    ULONG index_ = 0;
};

}  // namespace liana

#endif  // LIANA_WINDOWS_EDIT_SESSION_H
