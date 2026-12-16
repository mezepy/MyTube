import UIKit

final class LogViewController: UIViewController {
    private let text = UITextView()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Журнал"
        view.backgroundColor = .systemBackground
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        text.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(text)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            text.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            text.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            text.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
        ])
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Закрыть", style: .done, target: self, action: #selector(close))
        navigationItem.rightBarButtonItems = [
            UIBarButtonItem(title: "Копировать", style: .plain, target: self, action: #selector(copyLog)),
            UIBarButtonItem(title: "Обновить", style: .plain, target: self, action: #selector(refresh)),
        ]
        refresh()
    }

    @objc private func refresh() { text.text = Log.dump() }
    @objc private func copyLog() { UIPasteboard.general.string = Log.dump() }
    @objc private func close() { dismiss(animated: true) }
}
