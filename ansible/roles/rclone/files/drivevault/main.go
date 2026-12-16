// driveVault is a client-side encrypted Google Drive archive CLI backed by age and rclone.
//
// How it works:
//   - put:  Generates a unique 256-bit random passphrase and an obfuscated `<32-hex>.bin`
//           remote filename, streams the source file through age encryption while computing
//           its plaintext SHA-256, uploads the ciphertext via `rclone copyto`, records the
//           metadata/key in a local CSV ledger (`vault_ledger.csv`), and deletes the temp file.
//   - get:  Downloads the `.bin` file via `rclone copyto` (leaving remote intact during
//           transfer), decrypts and authenticates it with age, and verifies the plaintext
//           SHA-256 against the ledger. Only if both decryption and the SHA-256 checksum
//           succeed does it permanently delete the remote archive (`--drive-use-trash=false`)
//           and wipe the key in the CSV (unless `-keep-remote` is passed).
//   - list: Displays tracked archives, sizes, timestamps, and upload/delete status.
//
// Security & quantum resistance:
//   - Encryption: Uses purely symmetric age (`NewScryptRecipient`: scrypt -> HKDF-SHA-256 ->
//     ChaCha20-Poly1305 STREAM AEAD) with a fresh 256-bit `crypto/rand` key per file. Because
//     no public-key crypto (RSA/X25519) is used, it is immune to Shor's quantum algorithm.
//     Note that the age v1 spec wraps an internal 128-bit file key: this meets NIST Level 1
//     practical estimates against Grover's algorithm (due to poor quantum parallelization),
//     but does NOT meet NSA CNSA 2.0 standards, which disallow 128-bit and mandate 256-bit.
//   - Cloud privacy: Google Drive only sees opaque ciphertext, random `.bin` filenames,
//     approximate file sizes, and upload/delete timestamps—never contents or original names.
//   - Local trust boundary: `vault_ledger.csv` stores active keys and metadata in plaintext
//     (mode 0600). Keep it out of cloud-synced folders (OneDrive/Git) and on an encrypted disk.
//
// TODO: Future hardening improvements:
//   - Upgrade encryption from age v1 (128-bit internal file key) to true end-to-end 256-bit
//     symmetric encryption (e.g., streaming AES-256-GCM or XChaCha20-Poly1305) for CNSA 2.0
//     post-quantum margin.
//   - For `get`: decrypt to `<destPath>.partial` and atomically os.Rename to `<destPath>` only
//     after SHA-256 verification succeeds, so interrupted decrypts are clearly marked as partial.
//   - For `get`: call out.Sync() (fsync) before deleting the remote archive with --drive-use-trash=false.
//   - Handle SIGINT/SIGTERM/SIGHUP to clean up temporary `.dl_` / `.partial` files on disconnect.

package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/csv"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"text/tabwriter"
	"time"

	"filippo.io/age"
)

const ioBufSize = 1024 * 1024 // 1 MiB streaming buffer

var csvHeader = []string{
	"id", "original_name", "remote_name", "password",
	"sha256", "size_bytes", "uploaded_at", "status",
}

type Record struct {
	ID           string
	OriginalName string
	RemoteName   string
	Password     string
	SHA256       string
	SizeBytes    int64
	UploadedAt   string
	Status       string
}

func main() {
	if len(os.Args) < 2 {
		printUsage()
		os.Exit(1)
	}

	var err error
	switch os.Args[1] {
	case "put":
		err = runPut(os.Args[2:])
	case "get":
		err = runGet(os.Args[2:])
	case "list":
		err = runList(os.Args[2:])
	default:
		printUsage()
		os.Exit(1)
	}

	if err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}
}

func printUsage() {
	fmt.Fprintf(os.Stderr, `Usage:
  drivevault put  [-remote gdrive:vault] [-csv vault_ledger.csv] [-staging /path] <file>
  drivevault get  [-remote gdrive:vault] [-csv vault_ledger.csv] [-out .] [-keep-remote] <id-or-filename>
  drivevault list [-csv vault_ledger.csv]
`)
}

// runPut encrypts a local file, uploads it via rclone, records metadata/key to CSV, and cleans up temp ciphertext.
func runPut(args []string) error {
	fs := flag.NewFlagSet("put", flag.ExitOnError)
	remote := fs.String("remote", "gdrive:vault", "rclone destination remote:folder")
	csvPath := fs.String("csv", "vault_ledger.csv", "path to local CSV key ledger")
	staging := fs.String("staging", "", "directory for temporary encrypted file (defaults to source file dir)")
	fs.Parse(args)

	if fs.NArg() != 1 {
		return errors.New("put requires exactly one input file path")
	}

	srcPath := fs.Arg(0)
	info, err := os.Stat(srcPath)
	if err != nil {
		return fmt.Errorf("stat source file: %w", err)
	}
	if info.IsDir() {
		return errors.New("source path is a directory; tar it first (without compression if already compressed)")
	}

	id, err := randomHex(4) // 8-char lookup ID
	if err != nil {
		return err
	}
	remoteHex, err := randomHex(16) // 32-char obfuscated filename
	if err != nil {
		return err
	}
	password, err := randomHex(32) // 256-bit random symmetric key
	if err != nil {
		return err
	}
	remoteName := remoteHex + ".bin"

	stageDir := *staging
	if stageDir == "" {
		stageDir = filepath.Dir(srcPath)
	}
	tempEncPath := filepath.Join(stageDir, ".enc_"+remoteName)
	defer os.Remove(tempEncPath)

	fmt.Printf("[1/3] Encrypting %s (%.2f GiB) -> %s...\n",
		filepath.Base(srcPath), float64(info.Size())/(1024*1024*1024), tempEncPath)
	start := time.Now()

	hashHex, err := encryptFile(srcPath, tempEncPath, password)
	if err != nil {
		return fmt.Errorf("encryption failed: %w", err)
	}
	fmt.Printf("      Encrypted in %s (plaintext SHA-256: %s)\n", time.Since(start).Round(time.Millisecond), hashHex)

	remoteTarget := strings.TrimRight(*remote, "/") + "/" + remoteName
	fmt.Printf("[2/3] Uploading to %s via rclone...\n", remoteTarget)
	if err := runRclone("copyto", "-P", "--drive-chunk-size", "128M", tempEncPath, remoteTarget); err != nil {
		return fmt.Errorf("rclone upload failed: %w", err)
	}

	fmt.Printf("[3/3] Updating ledger %s...\n", *csvPath)
	rec := Record{
		ID:           id,
		OriginalName: filepath.Base(srcPath),
		RemoteName:   remoteName,
		Password:     password,
		SHA256:       hashHex,
		SizeBytes:    info.Size(),
		UploadedAt:   time.Now().UTC().Format(time.RFC3339),
		Status:       "uploaded",
	}

	records, err := loadCSV(*csvPath)
	if err != nil {
		return fmt.Errorf("load CSV (UPLOAD SUCCEEDED — SAVE KEY: id=%s remote=%s pass=%s): %w", id, remoteName, password, err)
	}
	records = append(records, rec)
	if err := saveCSVAtomic(*csvPath, records); err != nil {
		return fmt.Errorf("save CSV (UPLOAD SUCCEEDED — SAVE KEY: id=%s remote=%s pass=%s): %w", id, remoteName, password, err)
	}

	fmt.Printf("Done! ID: %s | Remote: %s\n", id, remoteName)
	return nil
}

// runGet downloads, decrypts, verifies SHA-256, permanently removes the file from Google Drive, and updates the CSV.
func runGet(args []string) error {
	fs := flag.NewFlagSet("get", flag.ExitOnError)
	remote := fs.String("remote", "gdrive:vault", "rclone source remote:folder")
	csvPath := fs.String("csv", "vault_ledger.csv", "path to local CSV key ledger")
	outDir := fs.String("out", ".", "directory to save decrypted file")
	staging := fs.String("staging", "", "directory for temporary downloaded ciphertext (defaults to -out)")
	keepRemote := fs.Bool("keep-remote", false, "do not delete the encrypted file from Google Drive after verifying")
	fs.Parse(args)

	if fs.NArg() != 1 {
		return errors.New("get requires an ID or original filename")
	}
	query := fs.Arg(0)

	records, err := loadCSV(*csvPath)
	if err != nil {
		return err
	}

	var matches []int
	for i, r := range records {
		if r.Status != "uploaded" {
			continue
		}
		if r.ID == query || r.OriginalName == query || r.RemoteName == query {
			matches = append(matches, i)
		}
	}
	if len(matches) == 0 {
		return fmt.Errorf("no active uploaded record matching %q in %s", query, *csvPath)
	}
	if len(matches) > 1 {
		fmt.Fprintln(os.Stderr, "Multiple active matches found; specify one of these IDs:")
		for _, idx := range matches {
			fmt.Fprintf(os.Stderr, "  %s  %s  (%s)\n", records[idx].ID, records[idx].OriginalName, records[idx].UploadedAt)
		}
		return errors.New("ambiguous target")
	}

	idx := matches[0]
	rec := &records[idx]

	destPath := filepath.Join(*outDir, rec.OriginalName)
	if _, err := os.Stat(destPath); err == nil {
		return fmt.Errorf("destination file already exists: %s (refusing to overwrite)", destPath)
	}

	stageDir := *staging
	if stageDir == "" {
		stageDir = *outDir
	}
	tempEncPath := filepath.Join(stageDir, ".dl_"+rec.RemoteName)
	defer os.Remove(tempEncPath)

	remoteTarget := strings.TrimRight(*remote, "/") + "/" + rec.RemoteName
	fmt.Printf("[1/3] Downloading %s via rclone...\n", remoteTarget)
	if err := runRclone("copyto", "-P", remoteTarget, tempEncPath); err != nil {
		return fmt.Errorf("rclone download failed: %w", err)
	}

	fmt.Printf("[2/3] Decrypting and verifying integrity -> %s...\n", destPath)
	start := time.Now()
	gotHash, err := decryptFile(tempEncPath, destPath, rec.Password)
	if err != nil {
		os.Remove(destPath)
		return fmt.Errorf("decryption failed (remote file left intact): %w", err)
	}
	if gotHash != rec.SHA256 {
		os.Remove(destPath)
		return fmt.Errorf("SHA-256 mismatch (expected %s, got %s); remote file left intact", rec.SHA256, gotHash)
	}
	fmt.Printf("      Decrypted & verified in %s (SHA-256 match)\n", time.Since(start).Round(time.Millisecond))

	if !*keepRemote {
		fmt.Printf("[3/3] Permanently deleting %s from Google Drive...\n", remoteTarget)
		if err := runRclone("deletefile", "--drive-use-trash=false", remoteTarget); err != nil {
			return fmt.Errorf("file decrypted cleanly, but remote deletion failed: %w", err)
		}
		records = append(records[:idx], records[idx+1:]...)
		if err := saveCSVAtomic(*csvPath, records); err != nil {
			return fmt.Errorf("remote deleted, but failed removing record from CSV: %w", err)
		}
	} else {
		fmt.Println("[3/3] Skipping remote deletion (-keep-remote set).")
	}

	fmt.Printf("Done! Restored to %s\n", destPath)
	return nil
}

func runList(args []string) error {
	fs := flag.NewFlagSet("list", flag.ExitOnError)
	csvPath := fs.String("csv", "vault_ledger.csv", "path to local CSV key ledger")
	fs.Parse(args)

	records, err := loadCSV(*csvPath)
	if err != nil {
		return err
	}
	if len(records) == 0 {
		fmt.Println("No records found.")
		return nil
	}

	w := tabwriter.NewWriter(os.Stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(w, "ID\tSTATUS\tSIZE (GiB)\tUPLOADED (UTC)\tORIGINAL NAME\tREMOTE NAME")
	for _, r := range records {
		fmt.Fprintf(w, "%s\t%s\t%.2f\t%s\t%s\t%s\n",
			r.ID, r.Status, float64(r.SizeBytes)/(1024*1024*1024), r.UploadedAt, r.OriginalName, r.RemoteName)
	}
	return w.Flush()
}

func encryptFile(srcPath, dstPath, password string) (string, error) {
	in, err := os.Open(srcPath)
	if err != nil {
		return "", err
	}
	defer in.Close()

	out, err := os.OpenFile(dstPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil {
		return "", err
	}
	defer out.Close()

	recipient, err := age.NewScryptRecipient(password)
	if err != nil {
		return "", err
	}

	ageWriter, err := age.Encrypt(out, recipient)
	if err != nil {
		return "", err
	}

	hasher := sha256.New()
	mw := io.MultiWriter(ageWriter, hasher)
	if _, err := io.CopyBuffer(mw, in, make([]byte, ioBufSize)); err != nil {
		return "", err
	}
	// Closing ageWriter flushes and authenticates the final STREAM chunk.
	if err := ageWriter.Close(); err != nil {
		return "", err
	}
	if err := out.Close(); err != nil {
		return "", err
	}

	return hex.EncodeToString(hasher.Sum(nil)), nil
}

func decryptFile(srcPath, dstPath, password string) (string, error) {
	in, err := os.Open(srcPath)
	if err != nil {
		return "", err
	}
	defer in.Close()

	identity, err := age.NewScryptIdentity(password)
	if err != nil {
		return "", err
	}

	ageReader, err := age.Decrypt(in, identity)
	if err != nil {
		return "", err
	}

	out, err := os.OpenFile(dstPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil {
		return "", err
	}
	defer out.Close()

	hasher := sha256.New()
	mw := io.MultiWriter(out, hasher)
	if _, err := io.CopyBuffer(mw, ageReader, make([]byte, ioBufSize)); err != nil {
		return "", err
	}
	if err := out.Close(); err != nil {
		return "", err
	}

	return hex.EncodeToString(hasher.Sum(nil)), nil
}

func runRclone(args ...string) error {
	cmd := exec.Command("rclone", args...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

func randomHex(nBytes int) (string, error) {
	b := make([]byte, nBytes)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

func loadCSV(path string) ([]Record, error) {
	f, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	defer f.Close()

	rows, err := csv.NewReader(f).ReadAll()
	if err != nil {
		return nil, err
	}
	if len(rows) <= 1 {
		return nil, nil
	}

	records := make([]Record, 0, len(rows)-1)
	for _, row := range rows[1:] {
		if len(row) < 8 {
			continue
		}
		sz, _ := strconv.ParseInt(row[5], 10, 64)
		records = append(records, Record{
			ID:           row[0],
			OriginalName: row[1],
			RemoteName:   row[2],
			Password:     row[3],
			SHA256:       row[4],
			SizeBytes:    sz,
			UploadedAt:   row[6],
			Status:       row[7],
		})
	}
	return records, nil
}

func saveCSVAtomic(path string, records []Record) error {
	tmpPath := path + ".tmp"
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil {
		return err
	}

	w := csv.NewWriter(f)
	if err := w.Write(csvHeader); err != nil {
		f.Close()
		os.Remove(tmpPath)
		return err
	}
	for _, r := range records {
		row := []string{
			r.ID, r.OriginalName, r.RemoteName, r.Password,
			r.SHA256, strconv.FormatInt(r.SizeBytes, 10), r.UploadedAt, r.Status,
		}
		if err := w.Write(row); err != nil {
			f.Close()
			os.Remove(tmpPath)
			return err
		}
	}
	w.Flush()
	if err := w.Error(); err != nil {
		f.Close()
		os.Remove(tmpPath)
		return err
	}
	if err := f.Close(); err != nil {
		os.Remove(tmpPath)
		return err
	}
	return os.Rename(tmpPath, path)
}
