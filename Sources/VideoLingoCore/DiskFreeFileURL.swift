import Foundation

extension URL {
    /// `standardizedFileURL`과 같은 경로를 디스크를 확인하지 않고 글자만으로 만듭니다.
    ///
    /// 폴더 검색이나 파일 선택 창이 준 URL은 `standardizedFileURL`을 부를 때마다 파일이 있는지 디스크에 묻습니다.
    /// 외장 디스크가 답하지 않으면 그 호출이 끝나지 않으므로, 화면에서 쓰는 URL은 이것으로 만듭니다.
    /// 결과를 다시 `standardizedFileURL`로 불러도 디스크를 보지 않습니다.
    public var diskFreeFileURL: URL {
        guard isFileURL else { return standardized }
        var path = path(percentEncoded: false)
        let hint: DirectoryHint = hasDirectoryPath ? .isDirectory : .notDirectory
        if path.contains("/.") || path.contains("//") {
            path = URL(filePath: path, directoryHint: hint).standardized.path(percentEncoded: false)
        }
        // /tmp, /var, /etc는 /private 아래를 가리키는 링크라 시스템도 짧은 쪽으로 적습니다.
        for name in ["/tmp", "/var", "/etc"] where path == "/private" + name || path.hasPrefix("/private" + name + "/") {
            path.removeFirst("/private".count)
        }
        return URL(filePath: path, directoryHint: hint)
    }
}
