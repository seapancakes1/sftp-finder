#include "CLibcurl.h"

CURLcode moor_curl_setopt_long(CURL *handle, CURLoption option, long value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode moor_curl_setopt_str(CURL *handle, CURLoption option, const char *value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode moor_curl_setopt_slist(CURL *handle, CURLoption option, struct curl_slist *list) {
    return curl_easy_setopt(handle, option, list);
}

CURLcode moor_curl_setopt_write_func(CURL *handle,
                                     size_t (*callback)(char *, size_t, size_t, void *),
                                     void *userdata) {
    CURLcode c1 = curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, callback);
    if (c1 != CURLE_OK) return c1;
    return curl_easy_setopt(handle, CURLOPT_WRITEDATA, userdata);
}

CURLcode moor_curl_setopt_read_func(CURL *handle,
                                    size_t (*callback)(char *, size_t, size_t, void *),
                                    void *userdata) {
    CURLcode c1 = curl_easy_setopt(handle, CURLOPT_READFUNCTION, callback);
    if (c1 != CURLE_OK) return c1;
    return curl_easy_setopt(handle, CURLOPT_READDATA, userdata);
}

CURLcode moor_curl_setopt_header_func(CURL *handle,
                                      size_t (*callback)(char *, size_t, size_t, void *),
                                      void *userdata) {
    CURLcode c1 = curl_easy_setopt(handle, CURLOPT_HEADERFUNCTION, callback);
    if (c1 != CURLE_OK) return c1;
    return curl_easy_setopt(handle, CURLOPT_HEADERDATA, userdata);
}

CURLcode moor_curl_setopt_xferinfo_func(CURL *handle,
                                        int (*callback)(void *, curl_off_t, curl_off_t, curl_off_t, curl_off_t),
                                        void *userdata) {
    CURLcode c1 = curl_easy_setopt(handle, CURLOPT_XFERINFOFUNCTION, callback);
    if (c1 != CURLE_OK) return c1;
    return curl_easy_setopt(handle, CURLOPT_XFERINFODATA, userdata);
}

CURLcode moor_curl_setopt_offt(CURL *handle, CURLoption option, curl_off_t value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode moor_curl_setopt_ptr(CURL *handle, CURLoption option, void *value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode moor_curl_getinfo_long(CURL *handle, CURLINFO info, long *out) {
    return curl_easy_getinfo(handle, info, out);
}

CURLcode moor_curl_getinfo_double(CURL *handle, CURLINFO info, double *out) {
    return curl_easy_getinfo(handle, info, out);
}
