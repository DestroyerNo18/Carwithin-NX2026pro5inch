package com.example.carwithin

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class LocalCarLifeHostTest {
    @Test
    fun automaticSelectionPreservesOppoAndExplicitSelectionCanOverrideIt() {
        val packages = setOf("com.oplus.ocar", "com.miui.carlink", "com.baidu.carlife")
        val hosts = LocalCarLifeHost.installed(packages::contains)
        assertEquals(LocalCarLifeHost.OPPO, LocalCarLifeHost.resolve(null, hosts))
        assertEquals(LocalCarLifeHost.XIAOMI, LocalCarLifeHost.resolve(LocalCarLifeHost.XIAOMI, hosts))
    }

    @Test
    fun missingPreferredHostFallsBackAndVivoRequiresBothPackages() {
        val packages = setOf("com.vivo.carlauncher", "com.baidu.carlife")
        val hosts = LocalCarLifeHost.installed(packages::contains)
        assertEquals(LocalCarLifeHost.BAIDU_CARLIFE, LocalCarLifeHost.resolve(LocalCarLifeHost.VIVO_JOVI, hosts))
        val withVivo = LocalCarLifeHost.installed((packages + "com.baidu.carlife.vivo")::contains)
        assertEquals(LocalCarLifeHost.VIVO_JOVI, LocalCarLifeHost.resolve(null, withVivo))
        assertNull(LocalCarLifeHost.resolve(null, emptyList()))
    }

    @Test
    fun honorAdapterIsNotUsedAsTheSamePhoneHost() {
        val onlyAdapter = setOf("com.baidu.carlife.honor")
        assertEquals(emptyList<LocalCarLifeHost>(), LocalCarLifeHost.installed(onlyAdapter::contains))
        assertEquals(true, LocalCarLifeHost.honorAdapterNeedsSeparateHost(onlyAdapter::contains))

        val withBaidu = onlyAdapter + "com.baidu.carlife"
        assertEquals(false, LocalCarLifeHost.honorAdapterNeedsSeparateHost(withBaidu::contains))
        assertEquals(LocalCarLifeHost.BAIDU_CARLIFE, LocalCarLifeHost.resolve(null,
            LocalCarLifeHost.installed(withBaidu::contains)))
    }

    @Test
    fun protocolTraitsFollowTheVerifiedHostBehaviour() {
        // OPPO Car+ is the verified baseline: CarLife 4.0, all channels opened before the handshake.
        assertEquals(0, LocalCarLifeHost.OPPO.protocolMinor)
        assertEquals(false, LocalCarLifeHost.OPPO.defersChannels)
        assertEquals(false, LocalCarLifeHost.OPPO.officialDeviceInfo)
        // Xiaomi CarWith only opens VIDEO..DATA after the HU version and negotiates 4.1.
        assertEquals(1, LocalCarLifeHost.XIAOMI.protocolMinor)
        assertEquals(true, LocalCarLifeHost.XIAOMI.defersChannels)
        assertEquals(true, LocalCarLifeHost.XIAOMI.officialDeviceInfo)
    }
}
