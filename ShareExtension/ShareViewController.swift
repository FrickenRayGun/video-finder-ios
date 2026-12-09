import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private var sharedURLString: String?
    private let priorityControl = UISegmentedControl(items: ["Queue Now", "Queue Later"])
    private let urlLabel = UILabel()
    private let sendButton = UIButton(type: .system)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 20.0 / 255.0, alpha: 1.0)
        setupUI()
        extractSharedURL()
    }

    private func setupUI() {
        let titleLabel = UILabel()
        titleLabel.text = "Send to Video Finder"
        titleLabel.font = .systemFont(ofSize: 18, weight: .bold)
        titleLabel.textColor = .white

        urlLabel.text = "Reading shared link..."
        urlLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        urlLabel.textColor = UIColor(white: 0.78, alpha: 1.0)
        urlLabel.numberOfLines = 3

        priorityControl.selectedSegmentIndex = 0
        priorityControl.selectedSegmentTintColor = UIColor(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0, alpha: 1.0)
        priorityControl.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .normal)
        priorityControl.setTitleTextAttributes([.foregroundColor: UIColor.black], for: .selected)

        sendButton.setTitle("Send to Importer", for: .normal)
        sendButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .bold)
        sendButton.backgroundColor = UIColor(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0, alpha: 1.0)
        sendButton.setTitleColor(.black, for: .normal)
        sendButton.layer.cornerRadius = 10
        sendButton.isEnabled = false
        sendButton.alpha = 0.5
        sendButton.addTarget(self, action: #selector(handleSend), for: .touchUpInside)

        let cancelButton = UIButton(type: .system)
        cancelButton.setTitle("Cancel", for: .normal)
        cancelButton.setTitleColor(UIColor(white: 0.75, alpha: 1.0), for: .normal)
        cancelButton.addTarget(self, action: #selector(handleCancel), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [titleLabel, urlLabel, priorityControl, sendButton, cancelButton])
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
            sendButton.heightAnchor.constraint(equalToConstant: 46),
        ])
    }

    private func extractSharedURL() {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            urlLabel.text = "No URL found."
            return
        }
        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { [weak self] data, _ in
                        let found = (data as? URL)?.absoluteString ?? (data as? String)
                        DispatchQueue.main.async { self?.applyFoundURL(found) }
                    }
                    return
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { [weak self] data, _ in
                        let text = data as? String
                        DispatchQueue.main.async { self?.applyFoundURL(text) }
                    }
                    return
                }
            }
        }
        urlLabel.text = "No shareable URL detected."
    }

    private func applyFoundURL(_ raw: String?) {
        let cleaned = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.hasPrefix("http") else {
            urlLabel.text = "No valid http(s) URL found."
            return
        }
        sharedURLString = cleaned
        urlLabel.text = cleaned
        sendButton.isEnabled = true
        sendButton.alpha = 1.0
    }

    @objc private func handleSend() {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let raw = sharedURLString,
              let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed) else {
            handleCancel()
            return
        }
        let priority = priorityControl.selectedSegmentIndex == 1 ? "later" : "now"
        guard let deepLink = URL(string: "videofinder://enqueue?priority=\(priority)&url=\(encoded)") else {
            handleCancel()
            return
        }
        var responder: UIResponder? = self
        while let current = responder {
            if let app = current as? UIApplication {
                app.open(deepLink, options: [:], completionHandler: nil)
                break
            }
            responder = current.next
        }
        extensionContext?.open(deepLink, completionHandler: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }

    @objc private func handleCancel() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }
}