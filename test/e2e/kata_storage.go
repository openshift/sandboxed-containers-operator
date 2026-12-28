package kata

import (
	"fmt"
)

const (
	accessModeRWO        = "ReadWriteOnce"
	volumeModeFilesystem = "Filesystem"
	defaultPVCSize       = "2Gi"
)

// PVCDescription describes a PersistentVolumeClaim. It renders a standalone
// claim through kataPVCTemplate.go.tmpl and also provides the claim spec of a
// generic ephemeral volume (VolumeConfig.claim).
type PVCDescription struct {
	name      string
	baseName  string
	namespace string
	// storageClass left empty omits storageClassName, so the cluster default applies.
	storageClass string
	accessMode   string // ReadWriteOnce, ReadWriteMany, ReadOnlyMany, ReadWriteOncePod
	volumeMode   string // Filesystem or Block
	size         string // Kubernetes quantity, e.g. "2Gi"
}

// NewPVCDescription returns an RWO Filesystem claim of defaultPVCSize on the
// cluster default StorageClass.
func NewPVCDescription(baseName string) *PVCDescription {
	return &PVCDescription{
		baseName:   baseName,
		accessMode: accessModeRWO,
		volumeMode: volumeModeFilesystem,
		size:       defaultPVCSize,
	}
}

// processPVCGoTemplate renders pvc to a temporary manifest and returns its path.
func processPVCGoTemplate(pvc *PVCDescription) (string, error) {
	configFile := setConfigFilePath(getRandomString()+"PVC.yaml", pvc.namespace)
	attributes := map[string]interface{}{
		"name":         pvc.name,
		"storageClass": pvc.storageClass,
		"accessMode":   pvc.accessMode,
		"volumeMode":   pvc.volumeMode,
		"size":         pvc.size,
	}
	if err := createConfigFileFromTemplate(attributes, getTemplatePath("kataPVCTemplate.go.tmpl"), configFile); err != nil {
		return "", fmt.Errorf("failed to process PVC template: %w", err)
	}
	return configFile, nil
}
